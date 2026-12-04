import Foundation

enum ChatSendOrigin: String, Equatable, Codable {
    case userInput
    case systemPlaceholder
}

enum ChatAttachmentPlaceholder {
    static let systemText = "（仅附件）"

    static func hidesBody(messageID: String, content: String, role: String,
                          attachmentCount: Int, markedIDs: Set<String>) -> Bool {
        guard role == "user", attachmentCount > 0, content == systemText,
              !messageID.isEmpty else { return false }
        return markedIDs.contains(messageID)
    }
}

final class ChatAttachmentPlaceholderStore {
    static let shared = ChatAttachmentPlaceholderStore()

    struct Limits {
        var perSession = 80
        var perScope = 60
    }

    struct Bucket: Equatable {
        var ids: [String]
        var writtenAt: Double

        init(ids: [String], writtenAt: Double) {
            self.ids = ids
            self.writtenAt = writtenAt
        }
    }

    private let defaults: UserDefaults
    private let limits: Limits
    private let lock = NSLock()
    private var confirmed: [String: [String: Bucket]] = [:]
    private var locals: [String: [String: Bucket]] = [:]
    private var loadedScopes: Set<String> = []
    private var marks: [String: Set<String>] = [:]

    init(defaults: UserDefaults = .standard, limits: Limits = Limits()) {
        self.defaults = defaults
        self.limits = limits
        purgeLegacyTimestampRecords()
    }

    private static func storageKey(_ scope: String) -> String {
        let parts = scope.split(separator: "|", maxSplits: 1,
                                omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            return "HermesChat.attachmentPlaceholder.v3."
                + Data(scope.utf8).base64EncodedString()
        }
        return ScopedKey.attachmentPlaceholder(scope: StorageScope(
            instanceID: String(parts[0]), accountScope: String(parts[1])))
    }

    private func purgeLegacyTimestampRecords() {
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix("HermesChat.attachmentPlaceholder.v1.") || key.hasPrefix("HermesChat.attachmentPlaceholder.v2.") {
            defaults.removeObject(forKey: key)
        }
    }

    private func cacheKey(_ scope: String, _ sessionID: String) -> String {
        scope + "\u{1e}" + sessionID
    }

    func rememberLocal(scope: String, sessionID: String, id: String) {
        guard !scope.isEmpty, !sessionID.isEmpty, !id.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var table = locals[scope] ?? [:]
        var list = table[sessionID]?.ids ?? []
        if !list.contains(id) { list.append(id) }
        table[sessionID] = Bucket(ids: Array(list.suffix(limits.perSession)), writtenAt: now())
        pruneLocked(&table)
        locals[scope] = table
        marks.removeAll()
    }

    func forgetLocal(scope: String, sessionID: String, id: String) {
        lock.lock()
        defer { lock.unlock() }
        guard var table = locals[scope], let bucket = table[sessionID] else { return }
        let list = bucket.ids.filter { $0 != id }
        if list.isEmpty { table.removeValue(forKey: sessionID) }
        else { table[sessionID] = Bucket(ids: list, writtenAt: bucket.writtenAt) }
        locals[scope] = table
        marks.removeValue(forKey: cacheKey(scope, sessionID))
    }

    func bind(scope: String, sessionID: String, localID: String, confirmedID: String) {
        guard !scope.isEmpty, !sessionID.isEmpty, !confirmedID.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        if !localID.isEmpty, var table = locals[scope], let bucket = table[sessionID] {
            let list = bucket.ids.filter { $0 != localID }
            if list.isEmpty { table.removeValue(forKey: sessionID) }
            else { table[sessionID] = Bucket(ids: list, writtenAt: bucket.writtenAt) }
            locals[scope] = table
        }
        var table = loadConfirmedLocked(scope)
        var list = table[sessionID]?.ids ?? []
        if !list.contains(confirmedID) { list.append(confirmedID) }
        table[sessionID] = Bucket(ids: Array(list.suffix(limits.perSession)), writtenAt: now())
        pruneLocked(&table)
        confirmed[scope] = table
        persistLocked(table, scope: scope)
        marks.removeValue(forKey: cacheKey(scope, sessionID))
    }

    func markedIDs(scope: String, sessionID: String) -> Set<String> {
        guard !scope.isEmpty, !sessionID.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let key = cacheKey(scope, sessionID)
        if let hit = marks[key] { return hit }
        var result = Set(loadConfirmedLocked(scope)[sessionID]?.ids ?? [])
        result.formUnion(locals[scope]?[sessionID]?.ids ?? [])
        marks[key] = result
        return result
    }

    func removeScope(_ scope: String) {
        lock.lock()
        defer { lock.unlock() }
        confirmed[scope] = [:]
        locals[scope] = [:]
        loadedScopes.insert(scope)
        marks.removeAll()
        defaults.removeObject(forKey: Self.storageKey(scope))
    }

    func clearAll() {
        lock.lock()
        defer { lock.unlock() }
        let scopes = Set(confirmed.keys).union(loadedScopes).union(locals.keys)
        confirmed = [:]
        locals = [:]
        loadedScopes = []
        marks.removeAll()
        for scope in scopes {
            defaults.removeObject(forKey: Self.storageKey(scope))
        }
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix("HermesChat.attachmentPlaceholder.v3.") {
            defaults.removeObject(forKey: key)
        }
    }

    private func loadConfirmedLocked(_ scope: String) -> [String: Bucket] {
        if let hit = confirmed[scope] { return hit }
        var table: [String: Bucket] = [:]
        if !loadedScopes.contains(scope),
           let data = defaults.data(forKey: Self.storageKey(scope)) {
            if let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
                for (session, ids) in decoded {
                    table[session] = Bucket(ids: ids, writtenAt: 0)
                }
            }
        }
        loadedScopes.insert(scope)
        pruneLocked(&table)
        confirmed[scope] = table
        return table
    }

    private func pruneLocked(_ table: inout [String: Bucket]) {
        for (session, bucket) in table {
            let kept = Array(bucket.ids.suffix(limits.perSession))
            if kept.isEmpty { table.removeValue(forKey: session) }
            else { table[session] = Bucket(ids: kept, writtenAt: bucket.writtenAt) }
        }
        guard table.count > limits.perScope else { return }
        let survivors = table
            .sorted { $0.value.writtenAt > $1.value.writtenAt }
            .prefix(limits.perScope)
        table = Dictionary(uniqueKeysWithValues: survivors.map { ($0.key, $0.value) })
    }

    private func now() -> Double { Date().timeIntervalSince1970 }

    private func persistLocked(_ table: [String: Bucket], scope: String) {
        let key = Self.storageKey(scope)
        let cleaned = table
            .filter { !$0.value.ids.isEmpty }
            .mapValues(\.ids)
        guard !cleaned.isEmpty else {
            defaults.removeObject(forKey: key)
            return
        }
        guard let data = try? JSONEncoder().encode(cleaned) else { return }
        defaults.set(data, forKey: key)
    }
}
