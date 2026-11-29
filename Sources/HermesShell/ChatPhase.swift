import Foundation

/// Local presentation and transport activity only. Message admission belongs
/// to the Outbox; execution authority belongs to verified Gateway evidence.
enum ChatPhase: Equatable {
    /// 无请求、无流、无本地缓存。唯一「可以发起新一轮」的静止态。
    case idle
    /// 显示磁盘历史，等待（或正在）联网核对。
    case cached(savedAt: Date, syncing: Bool)
    /// 首次加载或前台恢复，界面显示整页占位。
    case loading
    /// 静默同步历史，已有内容保持可见。
    case syncing
    /// 流已断开，正在用 GET 恢复后台状态。**本轮并未结束**。
    case reconnecting
    /// POST 已发出，还没拿到 stream id。
    case submitting
    /// 本轮在跑。`connected == false` 表示还没收到第一帧。
    case streaming(connected: Bool)
    /// 已请求停止，等服务端确认。
    case stopping
    /// 登录态失效。
    case needsLogin
}

// MARK: - 派生事实

extension ChatPhase {
    /// 「本轮未结束」：提交中、流式、重连、停止中都属于同一轮。
    /// **重连也算**——这正是 `canSendWhileRunning` 原先漏判的地方。
    var isRunning: Bool {
        switch self {
        case .submitting, .streaming, .reconnecting, .stopping: return true
        case .idle, .cached, .loading, .syncing, .needsLogin: return false
        }
    }

    /// 流是否已收到帧。只有 `.streaming` 携带这个信息。
    var isConnected: Bool {
        if case .streaming(let connected) = self { return connected }
        return false
    }

    var isLoading: Bool {
        switch self {
        case .loading: return true
        case .idle, .cached, .syncing, .reconnecting, .submitting, .streaming,
             .stopping, .needsLogin: return false
        }
    }

    /// 静默同步中。`.cached` 携带自己的 syncing 位；`.loading` 也同步中
    /// （原实现里 loading 与 syncing 同时置起，这里保持同一语义）。
    var isSyncing: Bool {
        switch self {
        case .syncing, .loading: return true
        case .cached(_, let syncing): return syncing
        case .idle, .reconnecting, .submitting, .streaming, .stopping, .needsLogin: return false
        }
    }

    var isCached: Bool {
        switch self {
        case .cached: return true
        case .idle, .loading, .syncing, .reconnecting, .submitting, .streaming,
             .stopping, .needsLogin: return false
        }
    }

    var cachedSince: Date? {
        if case .cached(let savedAt, _) = self { return savedAt }
        return nil
    }
}

extension ChatPhase {
    /// 迁移合法性：只拦「接线错误」级别的边，不拦业务分支。
    ///
    /// 登录失效后相位必须被**重新加载**才能离开——不可能凭空接上一条流、
    /// 也不可能直接进入「正在发送」。允许的边：重新加载（loading/syncing/cached）、
    /// 落回静止态、以及再次判定失效。
    static func isPlausibleTransition(from: ChatPhase, to: ChatPhase) -> Bool {
        guard case .needsLogin = from else { return true }
        switch to {
        case .idle, .loading, .syncing, .cached, .needsLogin: return true
        case .reconnecting, .submitting, .streaming, .stopping: return false
        }
    }
}


// MARK: - Single-run identity and completion policy (build179)

/// Immutable scope captured before any awaited network operation. A callback
/// cannot authorize a new send merely because its session still has a matching
/// title or its HTTP request returned successfully.
struct ChatRunContext: Equatable, Sendable {
    let instanceScope: String
    let sessionID: String
    let runID: String
    let revision: UInt

    func matches(instanceScope: String, sessionID: String, runID: String?,
                 revision: UInt, suspended: Bool) -> Bool {
        !suspended && !self.runID.isEmpty
            && self.instanceScope == instanceScope && self.sessionID == sessionID
            && self.runID == runID && self.revision == revision
    }
}

/// Every terminal handler and queued dispatch uses this one policy. STOP has
/// priority over an in-flight SSE terminal, and a verified reply cannot reset
/// a separately persisted user pause or a recovery safety pause.
enum ChatRuntimeCoordinator {
    enum TerminalAction: Equatable {
        case verifyStop
        case keepLocked
        case finishWithoutDispatch
        case finishAndDispatch
    }

    static func terminalAction(stopPending: Bool, sameRun: Bool,
                               terminalFrame: Bool, finalHistoryConfirmed: Bool,
                               successful: Bool, uncertain: Bool, userPaused: Bool,
                               recoveryPaused: Bool) -> TerminalAction {
        if stopPending { return .verifyStop }
        guard sameRun, terminalFrame, finalHistoryConfirmed, !uncertain else {
            return .keepLocked
        }
        return !successful || userPaused || recoveryPaused
            ? .finishWithoutDispatch : .finishAndDispatch
    }
}
