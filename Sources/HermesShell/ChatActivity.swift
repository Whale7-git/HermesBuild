import Foundation

enum SessionAttention: Equatable, Sendable {
    case none
    case login
    case approval
    case clarify
    case storage
    case cancelled
    case interrupted

    static func resolve(
        authenticationRequired: Bool,
        approvals: Int,
        clarifies: Int,
        storageDamaged: Bool,
        runCancelled: Bool,
        runInterrupted: Bool
    ) -> Self {
        if authenticationRequired { return .login }
        if approvals > 0 { return .approval }
        if clarifies > 0 { return .clarify }
        if storageDamaged { return .storage }
        if runCancelled { return .cancelled }
        if runInterrupted { return .interrupted }
        return .none
    }
}

enum ChatActivity: Equatable {
    case ready, loading, syncing, sending, connecting, replying, stopping
    case reconnecting, verifying, suspended, needsVerification, needsLogin, readOnly
    case waitingForApproval, waitingForClarify
    case cached(syncing: Bool)
    case tool(String)
    case failed

    var title: String {
        switch self {
        case .ready: return "就绪"
        case .loading: return "正在读取消息"
        case .syncing: return "正在更新消息"
        case .sending: return "正在发送"
        case .connecting: return "正在连接回复…"
        case .replying: return "Hermes 正在回复…"
        case .stopping: return "正在停止…"
        case .reconnecting: return "正在恢复连接"
        case .verifying: return "正在检查结果"
        case .suspended: return "连接已暂停"
        case .needsVerification: return "正在检查发送记录"
        case .needsLogin: return "登录已失效 · 请重新登录"
        case .readOnly: return "只读会话"
        case .waitingForApproval: return "等待你确认"
        case .waitingForClarify: return "等待你补充信息"
        case .cached(let syncing): return syncing ? "正在更新消息" : "离线消息"
        case .tool(let name): return "正在执行 \(name)…"
        case .failed: return "暂时无法完成"
        }
    }

    var showsProgress: Bool {
        switch self {
        case .loading, .syncing, .sending, .connecting, .replying, .stopping,
             .reconnecting, .verifying, .tool: return true
        case .cached(let syncing): return syncing
        default: return false
        }
    }

    static func activeToolIDs(messages: [ChatMessage], tools: [ChatTool]) -> Set<String> {
        let start = messages.lastIndex(where: { $0.role == "user" }) ?? messages.startIndex
        let anchors = Set(messages[start...].map(\.id))
        return Set(tools.compactMap { tool in
            guard !tool.done, !tool.isError, let anchor = tool.afterMessageID,
                  anchors.contains(anchor) else { return nil }
            return tool.id
        })
    }
}

struct SessionPresentationState: Equatable {
    let title: String
    let showsProgress: Bool
    let showsWarning: Bool
    let showsNotice: Bool
    let needsVerification: Bool
    let hasError: Bool
    let isReady: Bool
    let attention: SessionAttention
    let notice: String?
    let noticeText: String
    let reasoning: String

    var showsReasoning: Bool {
        !reasoning.isEmpty && !(showsProgress && title.hasPrefix("正在执行 "))
    }

    var showsTranscriptFooter: Bool {
        showsReasoning
    }

    init(activity: ChatActivity, transcriptAvailable: Bool,
         routineRecovery: Bool, requiresAction: Bool,
         verificationPending: Bool, errorPresent: Bool,
         warningPresent: Bool, notice: String?,
         noticeText: String? = nil, reasoning: String = "",
         attention: SessionAttention = .none) {
        let compactRecovery = transcriptAvailable && routineRecovery && !requiresAction
            && activity != .stopping && activity != .needsLogin
            && activity != .waitingForApproval && activity != .waitingForClarify
            && activity != .suspended && activity != .sending
        if compactRecovery {
            title = "正在同步…"
            showsProgress = true
            showsWarning = false
            showsNotice = false
            needsVerification = false
            hasError = false
            isReady = false
            self.notice = nil
            self.noticeText = title
        } else {
            title = activity.title
            showsProgress = activity.showsProgress
            showsWarning = warningPresent && !showsProgress
            showsNotice = warningPresent
            needsVerification = verificationPending
            hasError = errorPresent
            isReady = activity == .ready
            self.notice = notice
            self.noticeText = noticeText ?? title
        }
        self.reasoning = reasoning
        self.attention = attention
    }
}
