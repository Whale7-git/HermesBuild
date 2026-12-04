import Foundation

struct StorageScope: Hashable, Sendable {
    let instanceID: String
    let accountScope: String
    let sessionID: String?

    init(instanceID: String, accountScope: String, sessionID: String? = nil) {
        self.instanceID = instanceID
        self.accountScope = accountScope
        self.sessionID = sessionID
    }

    var namespaceHash: String {
        ScopedKey.legacyDigest([instanceID, accountScope])
    }

    var displayScope: String {
        instanceID + "|" + accountScope
    }

    var sessionKey: String {
        ScopedKey.legacyTuple([instanceID, accountScope, sessionID ?? ""])
    }

    var sessionHash: String {
        // File names historically hashed the JSON-encoded component array, not sessionKey.
        ScopedKey.legacyDigest([instanceID, accountScope, sessionID ?? ""])
    }
}

enum ScopedKey {
    static func legacyTuple(_ values: [String]) -> String {
        legacyTupleData(values).base64EncodedString()
    }

    static func legacyTupleData(_ values: [String]) -> Data {
        if let data = try? JSONEncoder().encode(values) { return data }
        let fallback = values.map { "\($0.utf8.count):\($0)" }.joined()
        return Data(("len:" + fallback).utf8)
    }

    static func decodeLegacyTuple(_ value: String) -> [String]? {
        if let data = Data(base64Encoded: value),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            return decoded
        }
        guard value.hasPrefix("len:"),
              let data = Data(base64Encoded: String(value.dropFirst(4))),
              let fallback = String(data: data, encoding: .utf8) else { return nil }
        var remaining = fallback[...]
        var result: [String] = []
        while !remaining.isEmpty {
            guard let separator = remaining.firstIndex(of: ":"),
                  let byteCount = Int(remaining[..<separator]),
                  byteCount >= 0 else { return nil }
            let body = remaining[remaining.index(after: separator)...]
            let end = body.utf8.index(body.utf8.startIndex, offsetBy: byteCount)
            guard let boundary = String.Index(end, within: body) else { return nil }
            result.append(String(body[..<boundary]))
            remaining = body[boundary...]
        }
        return result
    }

    static func legacyDigest(_ components: [String]) -> String {
        let bytes = (try? JSONEncoder().encode(components)) ?? Data()
        return legacyDigest(bytes)
    }

    static func legacyDigest(_ bytes: Data) -> String {
        var first: UInt64 = 14_695_981_039_346_656_037
        var second: UInt64 = 7_809_847_782_465_536_322
        for byte in bytes {
            first = (first ^ UInt64(byte)) &* 1_099_511_628_211
            second = (second ^ UInt64(byte)) &* 14_029_467_366_897_019_727
        }
        return String(format: "%016llx%016llx", first, second)
    }

    static func chatDraft(scope: StorageScope) -> String {
        "HermesNative.chatDraft.v2." + scope.sessionKey
    }

    static func legacyChatDraft(instanceID: String, sessionID: String) -> String {
        "HermesNative.chatDraft.v1." + legacyTuple([instanceID, sessionID])
    }

    static func reading(scope: StorageScope) -> String {
        "HermesNative.reading.v1." + scope.sessionKey
    }

    static func reader(scope: StorageScope) -> String {
        "HermesNative.reader.v1." + scope.sessionKey
    }

    static func cellState(scope: StorageScope) -> String {
        "HermesNative.cellState.v1." + scope.sessionKey
    }

    static func sessionTasks(scope: StorageScope) -> String {
        "HermesSessions.tasks.v1." + legacyTuple([scope.instanceID, scope.accountScope])
    }

    static func createdSessionRecovery(scope: StorageScope) -> String {
        "HermesSessions.createdRecovery.v1." + legacyTuple([scope.instanceID, scope.accountScope])
    }

    static func completedSessions(scope: StorageScope) -> String {
        "HermesSessions.completed.v1." + legacyTuple([scope.instanceID, scope.accountScope])
    }

    static func taskAcknowledgements(scope: StorageScope) -> String {
        "HermesTaskAck.v1." + legacyTuple([scope.instanceID, scope.accountScope])
    }

    static func recentModels(scope: StorageScope) -> String {
        "hermes.recentModels." + scope.displayScope
    }

    static func refreshClock(scope: StorageScope) -> String {
        "Hermes.sessionRefresh.lastSuccess." + Data(scope.displayScope.utf8).base64EncodedString()
    }

    static func imageRatio(scope: StorageScope) -> String {
        legacyDigest(Data(scope.displayScope.utf8))
    }

    static func attachmentPlaceholder(scope: StorageScope) -> String {
        "HermesChat.attachmentPlaceholder.v3." + Data(scope.displayScope.utf8).base64EncodedString()
    }

    static func tupleSuffix(_ key: String, prefixes: [String], suffixes: [String]) -> String? {
        let prefix = prefixes.first { key.hasPrefix($0) }
        guard let prefix else { return nil }
        let body = String(key.dropFirst(prefix.count))
        let suffix = suffixes
            .filter { body.hasSuffix($0) }
            .max { $0.count < $1.count }
        return suffix.map { String(body.dropLast($0.count)) } ?? body
    }

}
