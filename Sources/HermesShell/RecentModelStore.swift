import Foundation

final class RecentModelStore {
    static let shared = RecentModelStore()

    static let limit = 3

    private let defaults: UserDefaults
    private let lock = NSLock()
    private var cache: [String: [String]] = [:]
    private var loadedScopes: Set<String> = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    // MARK: - 读写

    func remember(scope: String, id: String) {
        guard !scope.isEmpty, !id.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        var list = loadLocked(scope)
        list.removeAll { $0 == id }
        list.insert(id, at: 0)
        if list.count > Self.limit { list = Array(list.prefix(Self.limit)) }
        cache[scope] = list
        persistLocked(list, scope: scope)
    }

    func ids(scope: String) -> [String] {
        guard !scope.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        return loadLocked(scope)
    }

    func availableIds(scope: String, in options: [ModelOption]) -> [String] {
        let known = Set(options.map(\.id))
        return ids(scope: scope).filter { known.contains($0) }
    }

    func remove(scope: String) {
        guard !scope.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        cache.removeValue(forKey: scope)
        loadedScopes.insert(scope)
        defaults.removeObject(forKey: Self.storageKey(scope))
    }

    func clearAll() {
        lock.lock()
        defer { lock.unlock() }
        for scope in cache.keys { defaults.removeObject(forKey: Self.storageKey(scope)) }
        for scope in loadedScopes { defaults.removeObject(forKey: Self.storageKey(scope)) }
        cache = [:]
        loadedScopes = []
    }

    // MARK: - 内部

    private func loadLocked(_ scope: String) -> [String] {
        if let hit = cache[scope] { return hit }
        loadedScopes.insert(scope)
        var list: [String] = []
        if let data = defaults.data(forKey: Self.storageKey(scope)),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            var seen: Set<String> = []
            for id in decoded where !id.isEmpty && !seen.contains(id) {
                seen.insert(id)
                list.append(id)
            }
            list = Array(list.prefix(Self.limit))
        }
        cache[scope] = list
        return list
    }

    private func persistLocked(_ list: [String], scope: String) {
        let key = Self.storageKey(scope)
        guard !list.isEmpty else {
            defaults.removeObject(forKey: key)
            return
        }
        guard let data = try? JSONEncoder().encode(list) else { return }
        defaults.set(data, forKey: key)
    }

    private static func storageKey(_ scope: String) -> String {
        let parts = scope.split(separator: "|", maxSplits: 1,
                                omittingEmptySubsequences: false)
        guard parts.count == 2 else { return "hermes.recentModels." + scope }
        return ScopedKey.recentModels(scope: StorageScope(
            instanceID: String(parts[0]), accountScope: String(parts[1])))
    }
}
