import Foundation

enum ChatHistoryIdentity {
    static func instanceID(id: UUID, baseURL: String) -> String {
        if let data = try? JSONEncoder().encode([id.uuidString, baseURL]) {
            return data.base64EncodedString()
        }
        let fallback = [id.uuidString, baseURL].map { "\($0.utf8.count):\($0)" }.joined()
        return "len:" + Data(fallback.utf8).base64EncodedString()
    }

    static func accountScope(instanceID: String, defaults: UserDefaults = .standard) -> String {
        let key = "HermesNative.historyAccount.v1." + instanceID
        if let value = defaults.string(forKey: key), UUID(uuidString: value) != nil { return value }
        let value = UUID().uuidString
        defaults.set(value, forKey: key)
        return value
    }

    @discardableResult
    static func rotate(instanceID: String, defaults: UserDefaults = .standard) -> String {
        let previous = accountScope(instanceID: instanceID, defaults: defaults)
        defaults.set(UUID().uuidString, forKey: "HermesNative.historyAccount.v1." + instanceID)
        return previous
    }
}
