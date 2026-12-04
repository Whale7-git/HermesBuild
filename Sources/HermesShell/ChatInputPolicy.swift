import Foundation

enum ChatInputPolicy {
    enum Action: Equatable { case edit, submit, consume }

    static func action(replacement: String, isReturnAction: Bool, composing: Bool,
                       returnSends: Bool, canSubmit: Bool) -> Action {
        guard isReturnAction, isReturnReplacement(replacement), !composing, returnSends else {
            return .edit
        }
        return canSubmit ? .submit : .consume
    }

    static func isReturnReplacement(_ value: String) -> Bool {
        ["\n", "\r", "\r\n", "\u{2028}", "\u{2029}"].contains(value)
    }
}

enum ChatComposerActionPolicy {
    static func showsSend(running: Bool, sendEnabled: Bool, hasReadyAttachments: Bool) -> Bool {
        !running || sendEnabled || hasReadyAttachments
    }

    static func reservesSendSlot(running: Bool, sendEnabled: Bool,
                                 hasReadyAttachments: Bool) -> Bool {
        running && !showsSend(running: running, sendEnabled: sendEnabled,
                              hasReadyAttachments: hasReadyAttachments)
    }

    static func showsActionRail(readOnly: Bool, running: Bool) -> Bool {
        !readOnly || showsStop(running: running)
    }

    static func showsStop(running: Bool) -> Bool { running }
}

enum ChatComposerFeedbackPolicy {
    static func blockingNotice(readOnly: Bool, explicitMessage: String?,
                               loading: Bool) -> String? {
        if let explicitMessage { return explicitMessage }
        guard readOnly else { return nil }
        return loading ? "正在读取会话…" : "当前无法保存新消息，请检查本地存储或会话权限"
    }

    static func sendHint(readOnly: Bool, loading: Bool, stopping: Bool,
                         composing: Bool, canSend: Bool, hasContent: Bool) -> String {
        if readOnly { return "当前无法保存新消息，请检查本地存储或会话权限" }
        if composing { return "输入法正在组合文字，请先完成输入" }
        if !canSend { return "暂时无法保存消息，请检查草稿或附件" }
        if !hasContent { return "请输入文字或添加附件" }
        if stopping { return "上一条正在停止，新消息可保存排队" }
        if loading { return "正在读取会话，新消息可保存排队" }
        return "发送当前消息"
    }

    static func stopHint(stopping: Bool, canStop: Bool) -> String {
        if stopping { return "已请求停止，等待服务端确认回复结束" }
        if !canStop { return "当前连接未就绪，暂不能请求停止" }
        return "请求停止当前回复；需等待服务端确认"
    }
}
