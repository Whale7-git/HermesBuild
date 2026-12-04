import Dispatch
import Foundation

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
        guard let ratio = normalized(ratio) else { return placeholderAspect }
        return 1 / ratio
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

    func ratio(for path: String) -> CGFloat? { values[path] }
    var count: Int { values.count }
}

final class ImageRatioStore {
    static let shared = ImageRatioStore()

    struct WriteToken: Equatable, Sendable {
        fileprivate let scope: String
        fileprivate let epoch: UInt64
        fileprivate let revision: UInt64
    }

    struct Limits {
        var entries = 300
        var maxAge: TimeInterval = 90 * 24 * 60 * 60
    }

    private struct Record: Codable {
        let session: String
        let path: String
        let ratio: Double
        let at: Double
    }

    private let directory: URL
    private let limits: Limits
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.hermes.image-ratio.io", qos: .utility)
    private var cache: [String: [String: Record]] = [:]
    private var loadedScopes: Set<String> = []
    private var loadingScopes: [String: WriteToken] = [:]
    private var snapshots: [String: ImageRatioSnapshot] = [:]
    private var dirtyScopes: Set<String> = []
    private var writeScheduled = false
    private var generation: UInt64 = 0
    private var scopeRevisions: [String: UInt64] = [:]

    func token(scope: String) -> WriteToken {
        lock.lock()
        defer { lock.unlock() }
        return tokenLocked(scope: scope)
    }

    private func tokenLocked(scope: String) -> WriteToken {
        WriteToken(scope: scope, epoch: generation, revision: scopeRevisions[scope] ?? 0)
    }

    private func acceptsLocked(_ token: WriteToken) -> Bool {
        token == tokenLocked(scope: token.scope)
    }

    init(directory: URL? = nil, limits: Limits = Limits()) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            self.directory = base.appendingPathComponent("HermesImageRatios", isDirectory: true)
        }
        self.limits = limits
    }

    private static func key(session: String, path: String) -> String {
        session + "\u{1f}" + path
    }

    private static func digest(_ value: String) -> String {
        var first: UInt64 = 14695981039346656037
        var second: UInt64 = 7809847782465536322
        for byte in Data(value.utf8) {
            first = (first ^ UInt64(byte)) &* 1099511628211
            second = (second ^ UInt64(byte)) &* 14029467366897019727
        }
        return String(format: "%016llx%016llx", first, second)
    }

    private func fileURL(scope: String) -> URL {
        directory.appendingPathComponent(Self.digest(scope) + ".json")
    }

    // MARK: - 读

    func snapshot(scope: String, sessionID: String) -> ImageRatioSnapshot {
        lock.lock()
        let cacheKey = scope + "\u{1e}" + sessionID
        if let hit = snapshots[cacheKey] {
            lock.unlock()
            return hit
        }
        let table = cache[scope] ?? [:]
        var values: [String: CGFloat] = [:]
        for record in table.values where record.session == sessionID {
            values[record.path] = CGFloat(record.ratio)
        }
        let snapshot = ImageRatioSnapshot(values: values)
        snapshots[cacheKey] = snapshot
        lock.unlock()
        preload(scope: scope)
        return snapshot
    }

    func preload(scope: String) {
        guard !scope.isEmpty else { return }
        lock.lock()
        let done = loadedScopes.contains(scope) || loadingScopes[scope] != nil
        let token = tokenLocked(scope: scope)
        if !done { loadingScopes[scope] = token }
        lock.unlock()
        guard !done else { return }

        ioQueue.async { [weak self] in
            self?.loadFromDisk(scope: scope, token: token)
        }
    }

    func preloadSynchronously(scope: String) {
        lock.lock()
        let token = tokenLocked(scope: scope)
        loadingScopes[scope] = token
        lock.unlock()
        ioQueue.sync { loadFromDisk(scope: scope, token: token) }
    }

    private func loadFromDisk(scope: String, token: WriteToken) {
        var table: [String: Record] = [:]
        if let data = try? Data(contentsOf: fileURL(scope: scope)),
           let records = try? JSONDecoder().decode([Record].self, from: data) {
            for record in records {
                table[Self.key(session: record.session, path: record.path)] = record
            }
        }
        lock.lock()
        defer { lock.unlock() }
        guard acceptsLocked(token) else { return }
        if loadingScopes[scope] == token { loadingScopes.removeValue(forKey: scope) }
        guard !loadedScopes.contains(scope) else { return }
        loadedScopes.insert(scope)
        let existing = cache[scope] ?? [:]
        table.merge(existing) { _, new in new }
        pruneLocked(&table)
        cache[scope] = table
        snapshots.removeAll()
    }

    // MARK: - 写

    func remember(token: WriteToken, sessionID: String, path: String, ratio: CGFloat) {
        let scope = token.scope
        guard !scope.isEmpty, !sessionID.isEmpty, !path.isEmpty,
              let normalized = InlineImageLayout.normalized(ratio) else { return }
        lock.lock()
        guard acceptsLocked(token) else { lock.unlock(); return }
        var table = cache[scope] ?? [:]
        let key = Self.key(session: sessionID, path: path)
        if let previous = table[key], abs(CGFloat(previous.ratio) - normalized) < 0.0001 {
            lock.unlock()
            return
        }
        table[key] = Record(session: sessionID, path: path,
                            ratio: Double(normalized), at: Date().timeIntervalSince1970)
        pruneLocked(&table)
        cache[scope] = table
        snapshots.removeAll()
        dirtyScopes.insert(scope)
        let schedule = !writeScheduled
        if schedule { writeScheduled = true }
        lock.unlock()
        preload(scope: scope)
        if schedule { scheduleWrite() }
    }

    private func scheduleWrite() {
        ioQueue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.writeDirty()
        }
    }

    private func writeDirty() {
        lock.lock()
        let scopes = dirtyScopes
        dirtyScopes.removeAll()
        writeScheduled = false
        var payloads: [(WriteToken, [String: Record])] = []
        for scope in scopes {
            if let table = cache[scope] { payloads.append((tokenLocked(scope: scope), table)) }
        }
        lock.unlock()

        for (token, table) in payloads {
            guard accepts(token) else { continue }
            persist(table, scope: token.scope)
        }
    }

    func flushPendingWrites() {
        ioQueue.sync { writeDirty() }
    }

    private func accepts(_ token: WriteToken) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return acceptsLocked(token)
    }

    // MARK: - 作用域

    func remove(scope: String) {
        lock.lock()
        scopeRevisions[scope, default: 0] &+= 1
        cache[scope] = [:]
        loadedScopes.insert(scope)
        loadingScopes.removeValue(forKey: scope)
        dirtyScopes.remove(scope)
        snapshots.removeAll()
        ioQueue.async { [weak self] in
            guard let self else { return }
            try? FileManager.default.removeItem(at: self.fileURL(scope: scope))
        }
        lock.unlock()
    }

    func clearAll() {
        lock.lock()
        generation &+= 1
        cache = [:]
        loadedScopes = []
        loadingScopes = [:]
        scopeRevisions = [:]
        snapshots.removeAll()
        dirtyScopes = []
        ioQueue.async { [weak self] in
            guard let self else { return }
            try? FileManager.default.removeItem(at: self.directory)
        }
        lock.unlock()
    }

    // MARK: - 落盘

    private func pruneLocked(_ table: inout [String: Record]) {
        let cutoff = Date().timeIntervalSince1970 - limits.maxAge
        table = table.filter { $0.value.at >= cutoff }
        guard table.count > limits.entries else { return }
        let newest = table.sorted { $0.value.at > $1.value.at }.prefix(limits.entries)
        table = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
    }

    private func persist(_ table: [String: Record], scope: String) {
        let records = table.values.sorted { $0.at > $1.at }
        guard !records.isEmpty else {
            try? FileManager.default.removeItem(at: fileURL(scope: scope))
            return
        }
        guard let data = try? JSONEncoder().encode(records) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: fileURL(scope: scope), options: .atomic)
        } catch {
        }
    }
}
