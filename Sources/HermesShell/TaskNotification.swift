import Foundation

struct TaskNotification: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case approvalPending
        case clarifyPending
        case runFinished
        case recoveryIssue

        var identifier: String {
            switch self {
            case .approvalPending: return "approval"
            case .clarifyPending: return "clarify"
            case .runFinished: return "finished"
            case .recoveryIssue: return "recovery"
            }
        }
    }

    let kind: Kind
    let instanceID: String
    let accountScope: String
    let sessionID: String
    let sessionTitle: String
    let stableID: String
}
