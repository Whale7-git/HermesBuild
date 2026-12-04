import Foundation

struct ChatCellStateStore {
    private let defaults: UserDefaults
    private let key: String

    init(instanceID: String, accountScope: String, sessionID: String, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let tuple = Self.encodedTuple([instanceID, accountScope, sessionID])
        self.key = "HermesNative.cellState.v1." + tuple
    }

    private static func encodedTuple(_ values: [String]) -> String {
        if let data = try? JSONEncoder().encode(values) { return data.base64EncodedString() }
        let fallback = values.map { "\($0.utf8.count):\($0)" }.joined()
        return "len:" + Data(fallback.utf8).base64EncodedString()
    }

    func loadCollapsed() -> Set<String> {
        guard let stored = defaults.stringArray(forKey: key) else { return [] }
        return Set(stored.compactMap(Self.sanitized))
    }

    func saveCollapsed(_ ids: Set<String>) {
        let cleaned = Set(ids.compactMap(Self.sanitized))
        if cleaned.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(cleaned.sorted(), forKey: key)
        }
    }

    func remove() {
        defaults.removeObject(forKey: key)
    }

    static func removeAll(instanceID: String, accountScope: String,
                          defaults: UserDefaults = .standard) {
        for name in defaults.dictionaryRepresentation().keys {
            guard name.hasPrefix(prefix) else { continue }
            let encoded = String(name.dropFirst(prefix.count))
            guard let data = Data(base64Encoded: encoded),
                  let tuple = try? JSONDecoder().decode([String].self, from: data),
                  tuple.count >= 2, tuple[0] == instanceID, tuple[1] == accountScope else { continue }
            defaults.removeObject(forKey: name)
        }
    }

    private static let prefix = "HermesNative.cellState.v1."

    private static func sanitized(_ id: String) -> String? {
        guard !id.isEmpty else { return nil }
        let bare = id.hasPrefix("m-") ? String(id.dropFirst(2)) : id
        guard !bare.hasPrefix("local-"), !bare.hasPrefix("streaming:") else { return nil }
        return id
    }
}
