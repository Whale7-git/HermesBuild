import Foundation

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
        case .loading: return "正在同步…"
        case .syncing: return "正在同步…"
        case .sending: return "正在发送…"
        case .connecting: return "正在连接回复…"
        case .replying: return "Hermes 正在回复…"
        case .stopping: return "正在停止…"
        case .reconnecting: return "连接中断，正在恢复…"
        case .verifying: return "正在同步…"
        case .suspended: return "连接已暂停"
        case .needsVerification: return "回复状态尚未确认"
        case .needsLogin: return "登录已失效 · 请重新登录"
        case .readOnly: return "只读会话"
        case .waitingForApproval: return "等待你确认"
        case .waitingForClarify: return "等待你补充信息"
        case .cached(let syncing): return syncing ? "正在同步…" : "离线历史"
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

enum ChatNoticeAction: Equatable {
    case details, reconcilePending, verifyStatus, retry

    static func choose(hasPendingSend: Bool, uncertain: Bool,
                       persistenceIssue: Bool, recoveryDegraded: Bool) -> ChatNoticeAction {
        if persistenceIssue { return .details }
        if hasPendingSend { return .reconcilePending }
        if uncertain { return .verifyStatus }
        if recoveryDegraded { return .details }
        return .retry
    }

    var title: String {
        switch self {
        case .details: return "详情"
        case .reconcilePending, .verifyStatus: return "同步状态"
        case .retry: return "重试"
        }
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
    let notice: String?
    let noticeText: String
    let reasoning: String

    var showsReasoning: Bool {
        !reasoning.isEmpty && !(showsProgress && title.hasPrefix("正在执行 "))
    }

    var showsTranscriptFooter: Bool {
        showsReasoning || notice != nil
    }

    init(activity: ChatActivity, transcriptAvailable: Bool,
         routineRecovery: Bool, requiresAction: Bool,
         verificationPending: Bool, errorPresent: Bool,
         warningPresent: Bool, notice: String?,
         noticeText: String? = nil, reasoning: String = "") {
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
    }
}
