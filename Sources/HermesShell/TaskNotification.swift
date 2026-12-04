import Foundation

struct TaskNotification: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case approvalPending
        case clarifyPending
        case runFinished
        case recoveryIssue
    }

    let kind: Kind
    let instanceID: String
    let accountScope: String
    let sessionID: String
    let sessionTitle: String
    let stableID: String
}
