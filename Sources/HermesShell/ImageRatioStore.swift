import Dispatch
import Foundation
import Synchronization

enum InlineImageLayout {
    static let placeholderAspect: CGFloat = 4.0 / 3.0
    static let longRatio: CGFloat = 2.0
    static let longHeight: CGFloat = 320
    static let maxHeight: CGFloat = 360
    static let ratioRange: ClosedRange<CGFloat> = 0.02...50

    static func normalized(_ ratio: CGFloat?) -> CGFloat? {
        guard let ratio, ratio.isFinite, ratioRange.contains(ratio) else { return nil }
        return ratio
    }

    static func isLong(ratio: CGFloat?) -> Bool {
        guard let ratio = normalized(ratio) else { return false }
        return ratio >= longRatio
    }

    static func aspect(ratio: CGFloat?) -> CGFloat {
        normalized(ratio).map { 1 / $0 } ?? placeholderAspect
    }

    static func maxHeight(ratio: CGFloat?) -> CGFloat {
        isLong(ratio: ratio) ? longHeight : maxHeight
    }
}

struct ImageRatioSnapshot: Equatable, Sendable {
    private let values: [String: CGFloat]
    static let empty = ImageRatioSnapshot(values: [:])

    init(values: [String: CGFloat]) {
        self.values = values
    }

    func ratio(for path: String) -> CGFloat? {
        values[path]
    }

    var count: Int {
        values.count
    }
}

final class ImageRatioStore: Sendable {
    static let shared = ImageRatioStore()

    struct WriteToken: Equatable, Sendable {
        fileprivate let scope: String
        fileprivate let epoch: UInt64
        fileprivate let revision: UInt64
    }

    struct Limits: Sendable {
        var entries = 300
        var maxAge: TimeInterval = 90 * 24 * 60 * 60
    }

    private struct Record: Codable, Sendable {
        let session: String
        let path: String
        let ratio: Double
        let at: Double
    }

    private struct State: Sendable {
        var cache: [String: [String: Record]] = [:]
        var loadedScopes = Set<String>()
        var loadingScopes: [String: WriteToken] = [:]
        var dirtyScopes = Set<String>()
        var writeScheduled = false
        var generation: UInt64 = 0
        var scopeRevisions: [String: UInt64] = [:]

        func tokenLocked(scope: String) -> WriteToken {
            WriteToken(scope: scope, epoch: generation,
                       revision: scopeRevisions[scope] ?? 0)
        }

        func acceptsLocked(_ token: WriteToken) -> Bool {
            token == tokenLocked(scope: token.scope)
        }
    }

    private let directory: URL
    private let limits: Limits
    private let state = Mutex(State())
    private let ioQueue = DispatchQueue(
        label: "com.hermes.image-ratio.io", qos: .utility
    )

    init(directory: URL? = nil, limits: Limits = Limits()) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(
                for: .cachesDirectory, in: .userDomainMask
            ).first ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            self.directory = base.appendingPathComponent(
                "HermesImageRatios", isDirectory: true
            )
        }
        self.limits = limits
    }

    private static func key(session: String, path: String) -> String {
        session + "\u{1f}" + path
    }

    private func fileURL(scope: String) -> URL {
        let parts = scope.split(
            separator: "|", maxSplits: 1, omittingEmptySubsequences: false
        )
        let identity = parts.count == 2
            ? ScopedKey.imageRatio(scope: StorageScope(
                instanceID: String(parts[0]), accountScope: String(parts[1])
            ))
            : ScopedKey.legacyDigest(Data(scope.utf8))
        return directory.appendingPathComponent(identity + ".json")
    }

    private func accepts(_ token: WriteToken) -> Bool {
        state.withLock { $0.acceptsLocked(token) }
    }

    func token(scope: String) -> WriteToken {
        state.withLock { $0.tokenLocked(scope: scope) }
    }

    func snapshot(scope: String, sessionID: String) -> ImageRatioSnapshot {
        let snapshot = state.withLock { current -> ImageRatioSnapshot in
            let table = current.cache[scope] ?? [:]
            var values: [String: CGFloat] = [:]
            for record in table.values where record.session == sessionID {
                values[record.path] = CGFloat(record.ratio)
            }
            return ImageRatioSnapshot(values: values)
        }
        preload(scope: scope)
        return snapshot
    }

    func preload(scope: String) {
        guard !scope.isEmpty else { return }
        let request = state.withLock { current -> (WriteToken, Bool) in
            let done = current.loadedScopes.contains(scope)
                || current.loadingScopes[scope] != nil
            let token = current.tokenLocked(scope: scope)
            if !done {
                current.loadingScopes[scope] = token
            }
            return (token, !done)
        }
        guard request.1 else { return }
        ioQueue.async { [weak self] in
            self?.loadFromDisk(scope: scope, token: request.0)
        }
    }

    func preloadSynchronously(scope: String) {
        let token = state.withLock { current -> WriteToken in
            let token = current.tokenLocked(scope: scope)
            current.loadingScopes[scope] = token
            return token
        }
        loadFromDisk(scope: scope, token: token)
    }

    private func loadFromDisk(scope: String, token: WriteToken) {
        var table: [String: Record] = [:]
        if let data = try? Data(contentsOf: fileURL(scope: scope)),
           let records = try? JSONDecoder().decode([Record].self, from: data) {
            for record in records {
                table[Self.key(session: record.session, path: record.path)] = record
            }
        }
        state.withLock { current in
            guard current.acceptsLocked(token) else { return }
            if current.loadingScopes[scope] == token {
                current.loadingScopes.removeValue(forKey: scope)
            }
            guard !current.loadedScopes.contains(scope) else { return }
            current.loadedScopes.insert(scope)
            table.merge(current.cache[scope] ?? [:]) { _, newer in newer }
            Self.pruneLocked(&table, limits: limits)
            current.cache[scope] = table
        }
    }

    func remember(token: WriteToken, sessionID: String, path: String,
                 ratio: CGFloat) {
        guard !token.scope.isEmpty, !sessionID.isEmpty, !path.isEmpty,
              let normalized = InlineImageLayout.normalized(ratio) else {
            return
        }
        let schedule = state.withLock { current -> Bool in
            guard current.acceptsLocked(token) else { return false }
            var table = current.cache[token.scope] ?? [:]
            let key = Self.key(session: sessionID, path: path)
            if let previous = table[key],
               abs(CGFloat(previous.ratio) - normalized) < 0.0001 {
                return false
            }
            table[key] = Record(
                session: sessionID, path: path, ratio: Double(normalized),
                at: Date().timeIntervalSince1970
            )
            Self.pruneLocked(&table, limits: limits)
            current.cache[token.scope] = table
            current.dirtyScopes.insert(token.scope)
            let shouldSchedule = !current.writeScheduled
            if shouldSchedule {
                current.writeScheduled = true
            }
            return shouldSchedule
        }
        preload(scope: token.scope)
        if schedule {
            ioQueue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.writeDirty()
            }
        }
    }

    private func writeDirty() {
        let payloads = state.withLock {
            current -> [(WriteToken, [String: Record])] in
            let scopes = current.dirtyScopes
            current.dirtyScopes.removeAll()
            current.writeScheduled = false
            return scopes.compactMap { scope in
                guard let table = current.cache[scope] else { return nil }
                return (current.tokenLocked(scope: scope), table)
            }
        }
        for (token, table) in payloads where accepts(token) {
            persist(table, scope: token.scope)
        }
    }

    func flushPendingWrites() {
        ioQueue.sync {
            writeDirty()
        }
    }

    func remove(scope: String) {
        state.withLock { current in
            current.scopeRevisions[scope, default: 0] &+= 1
            current.cache[scope] = [:]
            current.loadedScopes.insert(scope)
            current.loadingScopes.removeValue(forKey: scope)
            current.dirtyScopes.remove(scope)
        }
        let target = fileURL(scope: scope)
        ioQueue.async {
            try? FileManager.default.removeItem(at: target)
        }
    }

    func clearAll() {
        state.withLock { current in
            current.generation &+= 1
            current.cache = [:]
            current.loadedScopes = []
            current.loadingScopes = [:]
            current.scopeRevisions = [:]
            current.dirtyScopes = []
        }
        let directory = directory
        ioQueue.async {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private static func pruneLocked(_ table: inout [String: Record],
                                    limits: Limits) {
        let cutoff = Date().timeIntervalSince1970 - limits.maxAge
        table = table.filter { $0.value.at >= cutoff }
        guard table.count > limits.entries else { return }
        table = Dictionary(uniqueKeysWithValues: table.sorted {
            $0.value.at > $1.value.at
        }.prefix(limits.entries).map { ($0.key, $0.value) })
    }

    private func persist(_ table: [String: Record], scope: String) {
        let records = table.values.sorted { $0.at > $1.at }
        guard !records.isEmpty else {
            try? FileManager.default.removeItem(at: fileURL(scope: scope))
            return
        }
        guard let data = try? JSONEncoder().encode(records) else { return }
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
            try data.write(to: fileURL(scope: scope), options: .atomic)
        } catch {}
    }
}
