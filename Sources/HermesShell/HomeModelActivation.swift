import Foundation

enum SessionModelConfirmation {
    enum Failure: LocalizedError {
        case sessionMismatch
        case modelMismatch
        case providerUnavailable
        case providerMismatch

        var errorDescription: String? {
            switch self {
            case .sessionMismatch:
                return "暂时无法确认模型切换，仍显示原模型。请刷新当前会话。"
            case .modelMismatch:
                return "会话仍在使用原模型，请重新选择。"
            case .providerUnavailable:
                return "暂时无法确认模型提供方，仍显示原模型。请刷新当前会话。"
            case .providerMismatch:
                return "模型提供方与所选项不一致，请重新选择。"
            }
        }
    }

    static func verify(_ snapshot: ChatSnapshot, sessionID: String,
                       option: ModelOption) throws {
        guard snapshot.sessionID == sessionID else { throw Failure.sessionMismatch }
        guard snapshot.model == option.model else { throw Failure.modelMismatch }
        if let provider = option.providerID, !provider.isEmpty {
            guard let actual = snapshot.modelProvider, !actual.isEmpty else {
                throw Failure.providerUnavailable
            }
            guard actual == provider else { throw Failure.providerMismatch }
        }
    }
}
