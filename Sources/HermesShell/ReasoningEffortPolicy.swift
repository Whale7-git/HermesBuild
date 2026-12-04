import Foundation

enum ReasoningEffortPolicy {
    static let levels = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]
    static func validated(_ value: String?) -> String? {
        guard let value, levels.contains(value) else { return nil }
        return value
    }
    static func allowed(_ value: String?) -> Bool {
        value == nil || validated(value) != nil
    }
    static func preferenceKey(scope: String, sessionID: String) -> String {
        "hermes.reasoningEffort.v1.\(scope).\(sessionID)"
    }
}
