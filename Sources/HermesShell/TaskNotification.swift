import Foundation

struct TaskNotification: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case approvalPending = "approval", clarifyPending = "clarify"
        case runFinished = "finished", recoveryIssue = "recovery"
        var identifier: String { rawValue }
    }

    let kind: Kind
    let instanceID: String
    let accountScope: String
    let sessionID: String
    let sessionTitle: String
    let stableID: String
}
