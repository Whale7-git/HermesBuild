#if canImport(SwiftUI)
import SwiftUI
import Combine
#else
import Foundation
#endif

/// 纯策略，不依赖 UIKit/SwiftUI：仅当本次发送已受理且无错误、结果确定时才清空附件。
/// 被 guard 拒绝的重复发送（accepted == false）应保留附件供用户重试；结果不确定
/// （uncertain）或有错误时同样保留。
enum AttachmentResetPolicy {
    static func shouldReset(accepted: Bool, hasError: Bool, uncertain: Bool) -> Bool {
        accepted && !hasError && !uncertain
    }
}

/// 本轮正在跑时，新输入怎么处理。服务端三种语义都支持，默认 steer。
enum ChatSendMode: String, CaseIterable, Identifiable {
    /// 不打断当前轮，在下一个工具结果边界注入（对应 /api/chat/steer）。
    case steer
    /// 本轮跑完后自动发出。
    case queue
    /// 先停掉当前轮，再作为新消息发出。
    case interrupt

    var id: String { rawValue }

    var label: String {
        switch self {
        case .steer: return "引导"
        case .queue: return "排队"
        case .interrupt: return "打断"
        }
    }

    var icon: String {
        switch self {
        case .steer: return "arrow.turn.down.right"
        case .queue: return "text.append"
        case .interrupt: return "stop.circle"
        }
    }

    /// 输入栏按钮的无障碍说明：这里要讲清「会不会打断」。
    var hint: String {
        switch self {
        case .steer: return "当前回复继续跑，你的话在下一个工具结果处插进去"
        case .queue: return "等这轮回复结束再自动发出去"
        case .interrupt: return "立刻停掉这轮回复，然后发送"
        }
    }
}

/// 「发送结果未确认」的只读核对结论。只有 `.absent`（后台历史里确认没有这条）
/// 才允许重发：`.delivered` 说明服务端已受理，重发会重复执行工具调用；
/// `.failed` 说明核对本身没完成，任何重发都必须继续锁住。

/// 一条等待用户决定的审批请求。
///
/// 网关把 run 挂在 `waiting_for_approval` 上、SSE 不断开，所以这张卡片出现时
/// 本轮并没有结束；不回答的话任务会一直停在这儿。可选项由服务端给（两项或四项），
/// 客户端不猜——不同场景下 `session` / `always` 未必允许。
struct ChatPendingApproval: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let runID: String
    let requestID: String?
    /// The server's execution generation, required for canonical approval POST.
    let executionGeneration: Int
    let detail: String
    let command: String?
    let choices: [String]

    /// 解析一张审批帧。服务端两种形态都见过：WebUI 的 `question`/`description`，
    /// 网关的 `message` + `choices`。解析失败返回 nil，调用方退回到普通提示，
    /// 绝不能让一张看不懂的卡片占着屏幕。
    static func make(from frame: SSEFrame, runID: String?) -> ChatPendingApproval? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(frame.data.utf8)))
                as? [String: Any] else { return nil }
        let detail = ["message", "description", "question", "command"]
            .compactMap { object[$0] as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        guard let detail else { return nil }
        guard let requestID = (object["request_id"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !requestID.isEmpty,
              let generation = object["execution_generation"] as? Int,
              generation >= 0, let runID, !runID.isEmpty else { return nil }
        let allowed: Set<String> = ["once", "deny", "reject", "cancel"]
        let rawChoices = (object["choices"] as? [Any])?
            .compactMap { $0 as? String }
            .filter { !$0.isEmpty && allowed.contains($0.lowercased()) } ?? []
        // Neither a missing request identity nor absent server-provided choices
        // is an actionable approval. Never invent a grant from a partial SSE.
        var seenChoices = Set<String>()
        let choices = rawChoices.filter { seenChoices.insert($0).inserted }
        guard !choices.isEmpty else { return nil }
        let command = (object["command"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ChatPendingApproval(
            id: requestID, runID: runID, requestID: requestID,
            executionGeneration: generation,
            detail: detail,
            command: command?.isEmpty == true ? nil : command,
            choices: choices)
    }
}

enum PendingReconcileResult: Equatable {
    case delivered
    case absent
    case failed
}

@MainActor
final class NativeChatModel: ObservableObject {
    /// Compatibility spelling for the Outbox-owned pre-POST request record.
    typealias PendingSend = OutboxPendingSend

    // 这些状态分散在 `NativeChatModel+Send/Stream/Control` 三个扩展文件里被写入。
    // Swift 的 `private(set)` 只允许同文件写入，跨文件就会编译失败；而 `internal(set)`
    // 在 internal 类型上又是冗余修饰符（本工程开了 warnings-as-errors）。
    // 因此统一用默认访问级别：读取对外可见（视图需要），写入收敛在模块内。
    // 真正的外部隔离由「类型本身不导出到模块外」保证，不是靠 setter 修饰符。
    @Published var transcript = ChatTranscript()

    // Independent transport and authentication observations. Neither is
    // a global conversation phase or an input admission switch.
    @Published var streamActivity: GatewayStreamActivity = .detached
    @Published var authenticationRequired = false

    @Published var completedReplies: UInt = 0
    /// Sticky per chat page: once a recovery write fails, keep the limitation
    /// visible until the page is recreated. The backend flag itself may flip
    /// back after a later successful write; that does not make the failed run
    /// recoverable after relaunch.
    @Published var runRecoveryNoticeShown = false
    /// The latest authoritative snapshot may mark this session read-only.
    /// A failed content read is not authority to make a writable session
    /// read-only; execution and local delivery evidence remain the mutation
    /// owners until a successful snapshot says otherwise.
    @Published var readOnly = false
    /// Cached authoritative Gateway evidence, not an admission state machine.
    @Published var observedRun: GatewayRunObservation = .none
    /// Exact terminal observed Run awaiting an independent successor check.
    var awaitingObservedSuccessorOf: String?
    /// Delivery, disk health and Run evidence have independent owners.
    var submissionDisposition: OutboxDeliveryDisposition {
        get { messageOutbox.disposition }
        set { messageOutbox.disposition = newValue }
    }
    var outboxStorageHealth: OutboxStorageHealth {
        get { messageOutbox.storageHealth }
        set { messageOutbox.storageHealth = newValue }
    }
    var historyFresh: Bool {
        get { conversationStore.historyFresh }
        set { conversationStore.historyFresh = newValue }
    }
    var unresolvedExecutionOrDelivery: Bool {
        observedRun.isUnknown || messageOutbox.hasUnresolvedDelivery || pendingControlsAreIncomplete
    }
    var uncertain: Bool { unresolvedExecutionOrDelivery || (observedRun.isActive && !running) }
    /// 已离开会话页，连接暂停。**不代表本轮结束**——服务端那一轮仍在跑，
    /// 所以这是与相位正交的独立事实，不能塞进枚举。
    @Published var suspended = false
    /// 有一次 GET 归核对流程所有（`reconcilePending`）。与相位正交：
    /// 那次 GET 自身会走 `.syncing`，「核对中」和「同步中」必须同时成立。
    @Published var reconciling = false

    // Operation owners publish only their own changes. History progress can
    // coexist with transport activity without resetting that activity.
    var historyReadActivity: ConversationReadActivity {
        get { conversationStore.readActivity }
        set {
            guard newValue != conversationStore.readActivity else { return }
            #if canImport(SwiftUI)
            objectWillChange.send()
            #endif
            conversationStore.readActivity = newValue
        }
    }
    var submitting: Bool {
        get { messageOutbox.submissionInFlight }
        set { messageOutbox.submissionInFlight = newValue }
    }
    var loading: Bool { historyReadActivity == .initial }
    var syncing: Bool { historyReadActivity.isSyncing }
    var cachedHistoryDate: Date? { historyReadActivity.cachedSince }
    var running: Bool { submitting || streamActivity != .detached }
    var streamConnected: Bool { streamActivity == .streaming(connected: true) }
    var stopping: Bool { streamActivity == .stopping }
    var reconnecting: Bool { streamActivity == .reconnecting }
    /// A combined authority refresh must finish before legacy dispatch.
    /// Independent content-only reads are not represented by this activity.
    var dispatchIdle: Bool {
        !running && historyReadActivity == .idle && !authenticationRequired
    }

    /// Observe the backend after every operation that can write a run record.
    /// This never blocks sending: the current process still has the correct
    /// in-memory run ID and must not duplicate the POST.
    func noteRunRecoveryState() {
        guard api.runRecoveryUnavailable else { return }
        guard !runRecoveryNoticeShown else { return }
        runRecoveryNoticeShown = true
        recordRuntimeLog(.warning, "recovery",
            "run record persistence unavailable; relaunch recovery degraded")
    }

    @Published var olderOffset = 0
    /// True once a whole older page no longer fits the data budget. The cursor
    /// stays put, so the range is never skipped; UI explains how to read it.
    @Published var olderLimitReached = false
    /// Reading canonical history is independent of permission to send.
    /// Never replace optimistic/streamed rows or pending interactive controls.
    var canDisplayUnverifiedHistory: Bool {
        !runtimeRetired && !submitting && !stopping && !suspended &&
            streamID == nil && lastEventID == nil && pendingSend == nil &&
            pendingApprovals.isEmpty && pendingClarifies.isEmpty &&
            buffer.messages.allSatisfy {
                $0.sourceIndex != nil && $0.delivery == .confirmed &&
                    !$0.id.hasPrefix("streaming:") && !$0.id.hasPrefix("local-")
            }
    }
    var canLoadOlderHistory: Bool {
        cachedHistoryDate == nil && olderOffset > 0 && !olderLimitReached && !loadingOlder
            && !loading && !syncing && !submitting && !stopping && !reconciling && !suspended
            && (!uncertain || (unavailableRunStatusID != nil && canDisplayUnverifiedHistory))
    }
    @Published var error: String?
    @Published var notice: String?
    /// 本轮是以斜杠命令发起的（`/compress` 等）。
    ///
    /// 命令由服务端 agent 解释，客户端只负责原样转发。保留这份识别结果是为了在
    /// 服务端没有任何可见回应时补一条说明，避免用户误以为命令静默失败。
    /// 不发布：它只影响收尾时的一句提示，不参与界面求值。
    var pendingSlashCommand: ChatSlashCommand.Match?
    /// 仅当 `reconcilePending()` 用后台历史确认「没有这条」后才为 true。
    /// 视图据此才开放重发入口；其余时候必须保持锁定。
    @Published var pendingAbsent = false
    /// 当前挂起的审批请求。同一 run 可以同时有多个 requestID；按到达顺序
    /// 全部保留，重复帧按 `id` 原位更新，不能互相覆盖。
    @Published var incompletePendingControlsRunID: String?
    @Published var pendingApprovals: [ChatPendingApproval] = []
    /// Compatibility with existing single-slot readers. New UI code must render
    /// the full array so an older request is never hidden behind a newer one.
    var pendingApproval: ChatPendingApproval? { pendingApprovals.last }
    /// 审批到达时的外部通知钩子。
    ///
    /// 模型不认识 `AppState`，也不该认识：投递与否由上层决定（开关、前台抑制、
    /// 会话标题都在那里）。这里只把「哪个会话、哪个请求」交出去。
    var onApprovalArrived: ((_ sessionID: String, _ requestID: String?) -> Void)?
    /// Exact request resolution, used to remove its delivered/pending
    /// notification. This is intentionally separate from arrival: a page may
    /// observe the resolution after its account scope is no longer current.
    var onApprovalResolved: ((_ sessionID: String, _ requestID: String?) -> Void)?
    /// 正在回传审批，按钮期间禁用，避免连点发两次。
    @Published var approving = false
    var approvalSubmission = UUID()
    /// 当前挂起的补充信息请求。非 nil 时界面显示输入卡片，agent 停在服务端等答复。
    /// 与 `pendingApproval` 可以同时存在（一次执行里可能先问一句再要审批），
    /// 所以不能用同一个字段复用。
    @Published var pendingClarifies: [ChatPendingClarify] = []
    /// Compatibility with existing single-slot readers; newest request first
    /// for callers that still use the legacy accessor.
    var pendingClarify: ChatPendingClarify? { pendingClarifies.last }
    /// clarify 到达时的外部通知钩子（与审批同一套投递链路）。
    var onClarifyArrived: ((_ sessionID: String, _ requestID: String?) -> Void)?
    var onClarifyResolved: ((_ sessionID: String, _ requestID: String?) -> Void)?
    /// 正在回传补充信息，输入框/按钮期间禁用。
    @Published var clarifying = false
    var clarifySubmission = UUID()
    /// 每次 `stop()` 提交的身份。旧提交的 `defer` 不能收尾更新的 `.stopping`。
    var stopSubmission = UUID()
    /// One settled send at a time; the view removes only these uploaded refs.
    @Published var settledAttachmentPaths: [String] = []

    func settleAcceptedAttachments(_ paths: [String]) {
        guard !runtimeRetired else { return }
        #if canImport(UIKit)
        if let result = draftStore?.consumeSettledAttachmentPaths(Set(paths), sessionID: sessionID) {
            if result.succeeded { recordSuccessfulLocalWrite(record: .attachmentDraft) }
            else { recordLocalWrite(result, record: .attachmentDraft) }
        }
        #endif
        settledAttachmentPaths = paths
    }
    @Published private(set) var draftRecoveryUnreadable = false
    @Published var draft = "" {
        didSet {
            guard !runtimeRetired, !draftRecoveryUnreadable else { return }
            guard let result = draftStore?.save(draft) else { return }
            // The composer already reports its verified debounced writes. A
            // model-side save is a fallback; only its failure is sticky.
            if !result.succeeded { recordLocalWrite(result, kind: .draft) }
        }
    }
    /// The composer owns newly typed text. A late receipt must not erase
    /// a newer persisted draft while this runtime is offscreen.
    func clearOriginalDraft(_ original: String) {
        guard !runtimeRetired, draft == original else { return }
        if let store = draftStore {
            let current = store.loadDraftResult()
            guard current.result.succeeded, current.value == original else { return }
        }
        draft = ""
    }

    @Published var streamID: String?
    /// 会话当前模型（来自历史快照），用于输入栏显示真实标签。
    @Published var sessionModel: String?
    @Published var sessionProvider: String?
    @Published private(set) var requestedReasoningEffort: String?
    private var reasoningPreferenceKey: String {
        ReasoningEffortPolicy.preferenceKey(scope: displayScope, sessionID: sessionID)
    }
    /// Persist a local per-session preference, not a global Hermes setting.
    func chooseReasoningEffort(_ effort: String?) {
        guard api.supportsReasoningEffort, ReasoningEffortPolicy.allowed(effort) else { return }
        requestedReasoningEffort = effort
        if let effort { UserDefaults.standard.set(effort, forKey: reasoningPreferenceKey) }
        else { UserDefaults.standard.removeObject(forKey: reasoningPreferenceKey) }
    }
    /// 本轮思考过程。单独存放，绝不拼进正文，避免污染 Markdown 与复制内容。
    @Published var reasoning: String = ""
    let sessionID: String
    let api:NativeChatService
    private(set) var runtimeRetired = false
    /// A cold offscreen owner may read history and attach SSE, but cannot
    /// dispatch an original turn or queued POST before a presentation claims it.
    var recoveryOnly = false
    /// One transport owner for concurrent server FIFO admission. The durable
    /// row, not this transient ticket, records what happened across restart.
    var serverQueueDeliveryID: String?
    /// Verified once per capability-cache window. Only a Gateway that proves
    /// FIFO, durable idempotency and unknown-run resolution may defer an older
    /// unresolved Run while a later keyed message proceeds.
    @Published var serverFIFOAdmissionVerified = false
    var serverFIFOAuthorityTask: Task<Void, Never>?
    @Published var attachmentPreparationID: String?
    let outboxAttachmentDelivery = MessageOutbox.AttachmentDelivery()
    @Published var settledLocalAttachmentIDs: [UUID] = []
    /// Presentation priority affects read-only polling, not send authority.
    var recoveryPresentationVisible = true

    func setRecoveryPresentationVisible(_ visible: Bool) {
        guard recoveryPresentationVisible != visible else { return }
        recoveryPresentationVisible = visible
        if visible { scheduleAutomaticReconciliation(immediate: true) }
    }
    var recoveryCheckpointRead = false
    var lastCheckpointWrite: TimeInterval = -.infinity
    private var checkpointEncodingTask: Task<Data?, Never>?
    private var checkpointEncodingTicket: UUID?

    /// Invalidate a detached encoder before a new projection or durable
    /// receipt can replace its original identity.
    func cancelCheckpointEncoding() {
        checkpointEncodingTicket = nil
        checkpointEncodingTask?.cancel()
        checkpointEncodingTask = nil
    }

    /// A checkpoint is optimization/display state, never authority to send.
    /// Exact accepted receipt, session scope and full cursor projection are
    /// checked again against current server history before use.
    func persistRecoveryCheckpoint(force: Bool = false) {
        if force { cancelCheckpointEncoding() }
        guard !runtimeRetired, checkpointEncodingTask == nil,
              let store = draftStore, let receipt = activeTurnRecovery,
              receipt.terminalStatus == nil, pendingSend == nil,
              streamID == receipt.runID, let cursor = lastEventID else { return }
        // A preceding archive may still be awaiting its canonical boundary.
        // Save the exact cursor and local projection even in that case.
        let historyEnd = confirmedHistoryEnd
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastCheckpointWrite >= 2 else { return }
        // Resume validity and payload cost scan the complete projection. Run
        // them only after the cheap time/capability fence, not for every frame.
        guard buffer.canPersistCheckpoint(
            at: cursor, maxBytes: LocalDataFileStore.maxCheckpointBytes) else { return }
        lastCheckpointWrite = now
        let checkpoint = RunRecoveryCheckpoint(version: 1, scope: displayScope,
            sessionID: sessionID, receipt: receipt, historyEnd: historyEnd,
            olderOffset: olderOffset, cursor: cursor, projection: buffer,
            approvals: pendingApprovals, clarifies: pendingClarifies)
        // A forced background/approval boundary keeps the synchronous
        // atomic write contract. Routine token events encode an immutable
        // value off-main, with at most one outstanding encoder per owner.
        if force {
            guard let encoded = try? JSONEncoder().encode(checkpoint) else { return }
            _ = store.saveCheckpoint(encoded)
            return
        }
        let ticket = UUID()
        let generation = revision
        checkpointEncodingTicket = ticket
        let encoder = Task.detached(priority: .utility) { () -> Data? in
            guard !Task.isCancelled else { return nil }
            return try? JSONEncoder().encode(checkpoint)
        }
        checkpointEncodingTask = encoder
        Task { [weak self] in
            let encoded = await encoder.value
            guard let self, self.checkpointEncodingTicket == ticket else { return }
            self.checkpointEncodingTask = nil
            self.checkpointEncodingTicket = nil
            guard !self.runtimeRetired, !self.suspended,
                  self.revision == generation, self.activeTurnRecovery == receipt,
                  self.pendingSend == nil, self.streamID == receipt.runID,
                  self.lastEventID != nil, !self.buffer.terminal,
                  let encoded else { return }
            // Commit only on the model actor. A newer force-save, reset,
            // receipt retirement or scope retirement cannot be overwritten.
            _ = store.saveCheckpoint(encoded)
        }
    }

    func restoreRecoveryCheckpoint(from snapshot: ChatSnapshot) {
        guard !recoveryCheckpointRead, snapshot.activeRunEvidence != .unknown else { return }
        recoveryCheckpointRead = true
        // A delayed authoritative GET must never replace a newer in-memory
        // stream accumulator with an older disk replay point.
        guard lastEventID == nil, let store = draftStore, let receipt = activeTurnRecovery,
              receipt.terminalStatus == nil, pendingSend == nil,
              let data = store.loadCheckpoint().value,
              let saved = try? JSONDecoder().decode(RunRecoveryCheckpoint.self, from: data),
              let projection = saved.resumeProjection(scope: displayScope, sessionID: sessionID,
                  receipt: receipt, snapshot: snapshot) else { return }
        buffer = projection
        lastEventID = saved.cursor
        olderOffset = saved.olderOffset
        // Only current server control evidence can make a card actionable;
        // saved controls must not reauthorize an already answered request.
        flush()
    }
    var recoveryInstanceID: String?
    @Published var lastFinalizedRecord: RunFinalizedRecord?
    var lastFinalizedOutcome: RunTerminalStatus? {
        switch observedRun {
        case .settled(_, let outcome): return outcome
        case .none: return lastFinalizedRecord?.outcome
        case .active, .unknown: return nil
        }
    }

    #if !canImport(SwiftUI)
    func saveFinalizedOutcome(runID: String, outcome: RunTerminalStatus, history: ChatSnapshot) -> Bool {
        let record = RunFinalizedRecord(scope: displayScope, sessionID: sessionID, runID: runID,
            outcome: outcome, historyEnd: history.rawMessageEndIndex, headID: history.messages.last?.id)
        guard let data = try? JSONEncoder().encode(record) else {
            recordLocalWrite(.failed(.encoding), record: .runOutcome)
            return false
        }
        let result = draftStore?.saveRunOutcome(data) ?? .ok
        guard result.succeeded else {
            recordLocalWrite(result, record: .runOutcome)
            return false
        }
        recordSuccessfulLocalWrite(record: .runOutcome)
        lastFinalizedRecord = record
        return true
    }
    #endif
    var recoveryOwnerKey: RecoveryScheduler.OwnerKey {
        .init(scope: displayScope.isEmpty ? String(describing: ObjectIdentifier(api)) : displayScope,
              session: sessionID)
    }
    private var recoveryInstance: String {
        recoveryInstanceID ?? (displayScope.isEmpty ? String(describing: ObjectIdentifier(api)) : displayScope)
    }

    /// Delivery proof joins a canonical head with a fresh execution
    /// observation. Older content pages never cause Run-status requests.
    func readDeliveryEvidenceHead() async throws -> ChatSnapshot {
        if api.separatesRunAndHistory {
            let run = try await recoveryRunEvidence()
            try Task.checkCancellation()
            guard !runtimeRetired, !suspended else { throw CancellationError() }
            let page = try await api.readHistoryPage(sessionID: sessionID, before: nil)
            return try ChatSnapshot(page: page, run: run)
        }
        return try await RecoveryScheduler.shared.perform(instance: recoveryInstance, session: sessionID) {
            try await api.history(sessionID: sessionID, before: nil)
        }
    }

    /// Load a scoped execution observation without waiting for message data.
    /// Existing accepted receipts are the only source for index repair.
    func recoveryRunEvidence() async throws -> SessionRunEvidence {
        try await RecoveryScheduler.shared.perform(instance: recoveryInstance, session: sessionID) {
            try Task.checkCancellation()
            guard !runtimeRetired, !suspended else { throw CancellationError() }
            if let receipt = activeTurnRecovery {
                if let outcome = receipt.terminalStatus {
                    api.restoreVerifiedRunTerminal(sessionID: sessionID, runID: receipt.runID, outcome: outcome)
                } else {
                    if queuedTurns.contains(where: {
                        $0.id == receipt.queuedTurnID && $0.acceptedRunID == receipt.runID &&
                        $0.submissionKey == receipt.submissionKey
                    }) {
                        _ = api.adoptServerQueuedRunIdentity(sessionID: sessionID, runID: receipt.runID)
                    } else {
                        api.restoreAcceptedRunIdentity(sessionID: sessionID, runID: receipt.runID)
                    }
                }
            }
            return try await api.fetchSessionRunEvidence(sessionID: sessionID)
        }
    }

    func recoveryProbe(sessionID: String, runID: String) async throws -> ActiveRunProbe {
        try await RecoveryScheduler.shared.perform(instance: recoveryInstance, session: sessionID) {
            try await api.probeActiveRun(sessionID: sessionID, runID: runID)
        }
    }
    var runtimeLogToken: RuntimeLogToken?
    #if canImport(UIKit)
    private var runtimeObservation: AnyCancellable?
    private var runtimeObservationScheduled = false

    func observeRuntime(_ action: @escaping @MainActor () -> Void) {
        runtimeObservation = objectWillChange.sink { [weak self] in
            guard let self, !self.runtimeRetired, !self.runtimeObservationScheduled else { return }
            self.runtimeObservationScheduled = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.runtimeObservationScheduled = false
                guard !self.runtimeRetired else { return }
                action()
            }
        }
    }
    #endif

    var hasUnsettledRuntime: Bool {
        streamTask != nil || running || submitting || reconciling || syncing || loading ||
            uncertain || pendingSend != nil || activeTurnRecovery != nil ||
            sendingWhileRunning || approving || clarifying
    }

    func retireRuntime() {
        guard !runtimeRetired else { return }
        runtimeRetired = true
        serverFIFOAuthorityTask?.cancel()
        serverFIFOAuthorityTask = nil
        cancelCheckpointEncoding()
        #if canImport(UIKit)
        runtimeObservation?.cancel()
        runtimeObservation = nil
        #endif
        onAuthenticationRequired = nil
        onApprovalArrived = nil; onApprovalResolved = nil
        onClarifyArrived = nil; onClarifyResolved = nil
        disconnect()
    }

    /// Do not export server response bodies or localized errors into diagnostics.
    static func runtimeErrorCategory(_ error: Error) -> String {
        if let urlError = error as? URLError { return "url:\(urlError.code.rawValue)" }
        if error is CancellationError { return "cancelled" }
        if let presented = error as? HermesErrorPresentationProviding {
            return presented.diagnosticCategory
        }
        return String(describing: type(of: error))
    }

    func recordRuntimeLog(_ level: RuntimeLogRecorder.Level, _ tag: String, _ message: String) {
        guard !runtimeRetired else { return }
        let recorder = RuntimeLogRecorder.shared
        if let current = recorder.currentToken(),
           current.scope.sessionID == sessionID,
           current.scope.instanceID + "|" + current.scope.accountScope == displayScope {
            runtimeLogToken = current
        }
        guard let token = runtimeLogToken else { return }
        recorder.record(level, tag, message, token: token)
    }
    var onAuthenticationRequired: (() -> Void)?
    let draftStore:ChatDraftStore?
    let historyStore:ChatHistoryStore?
    var conversationStore = ConversationStore()
    var historyReadAttempted: Bool {
        get { conversationStore.hasAttemptedCacheRead }
        set { conversationStore.hasAttemptedCacheRead = newValue }
    }
    var confirmedHistory: ChatHistoryRecord? {
        get { conversationStore.confirmedHistory }
        set { conversationStore.confirmedHistory = newValue }
    }
    var confirmedHistoryEnd: Int? {
        get { conversationStore.confirmedEnd }
        set { conversationStore.confirmedEnd = newValue }
    }
    /// Boundary captured BEFORE the latest POST. Build166 restores it from
    /// ActiveTurnRecovery on relaunch; missing evidence remains inconclusive.
    var activeTurnHistoryBoundary: Int? { activeTurnRecovery?.historyEnd }
    private(set) var activeTurnRecovery: ActiveTurnRecovery? {
        get { messageOutbox.acceptedReceipt }
        set { messageOutbox.restoreAccepted(newValue) }
    }
    /// Completed Run content is display-only and never a source of admission.
    /// Each record has its own protected storage lifetime.
    var archivedRunReplies: [RunReplyArchive] { conversationStore.archives }
    var archiveBackfillTask: Task<Void, Never>?
    var archiveBackfillTicket: UUID?
    /// A message-only refresh owns no execution state or admission lock.
    /// A new submission advances revision and invalidates this owner.
    var historyContentReadGeneration: UInt?
    /// Runtime-only proof for the current explicit send's visual anchor.
    var latestSubmissionFocus: ChatTurnFocusProof?
    /// Latest authoritative tail, retained only for bounded read-only recovery.
    /// Older verification pages are never inserted into the visible transcript.
    var latestRecoverySnapshot: ChatSnapshot?
    // Runtime-only compact lookback, exact receipt/head scoped. A cold start
    // re-verifies from the canonical head rather than trusting old proof.
    var acceptedHistoryWalk: RecoveryHistoryWalk?
    var pendingHistoryWalk: RecoveryHistoryWalk?
    var recoveryPagesPerPass = 63
    /// Known missing status record; sparse read-only session recovery and
    /// explicit refresh remain available, never permission to replay a POST.
    @Published var unavailableRunStatusID: String?
    @Published var activeRecoveryUnreadable = false
    var authenticationReported = false
    var streamTask: Task<Void,Never>?
    /// One bounded receipt probe per receipt/page. The task is cancelled by
    /// disconnect or a newer load, and only `.alive` can attach the run.
    var activeRunProbeTask: Task<Void,Never>?
    var activeRunProbeRunID: String?
    var activeRunProbeTicket: UUID?
    /// A single, cancellable read-only recovery owner for uncertain sends/runs.
    /// It never submits a chat POST or resumes a user-paused queue.
    var automaticReconciliationTask: Task<Void, Never>?
    var automaticReconciliationTicket: UUID?
    var automaticReconciliationWaiting = false
    @Published var automaticRecoveryQuiet = false
    var automaticReconciliationSteadyNanoseconds: UInt64 = 3_000_000_000
    var automaticReconciliationOffscreenNanoseconds: UInt64 = 10_000_000_000
    var automaticReconciliationUnavailableNanoseconds: UInt64 = 20_000_000_000
    /// Missing status is distinct from an ordinary outage or a known live
    /// task. Bound automatic attempts per exact unavailable Run in foreground.
    var exhaustedUnavailableRunID: String?
    let automaticUnavailableProbeLimit = 6
    var automaticDeepRecoveryRetryNanoseconds: UInt64 = 30_000_000_000

    /// Duration of a healthy task is deliberately not an input. Only
    /// presentation, missing status and consecutive failures affect cadence.
    func automaticReconciliationDelay(attempt: Int, failures: Int) -> UInt64 {
        let steady = recoveryPresentationVisible
            ? automaticReconciliationSteadyNanoseconds
            : automaticReconciliationOffscreenNanoseconds
        let normal = unavailableRunStatusID != nil
            ? max(steady, automaticReconciliationUnavailableNanoseconds)
            : steady
        if failures > 0, !automaticReconciliationDelaysNanoseconds.isEmpty {
            return max(normal, automaticReconciliationDelaysNanoseconds[
                min(failures - 1, automaticReconciliationDelaysNanoseconds.count - 1)])
        }
        if attempt == 0, unavailableRunStatusID == nil, recoveryPresentationVisible {
            return min(normal, automaticReconciliationDelaysNanoseconds.first ?? normal)
        }
        return normal
    }
    // Transport evidence only, not delivery or terminal evidence.
    var reapedTransportRunID: String?
    var hidesRoutineRecoveryNotice: Bool {
        automaticRecoveryQuiet && unavailableRunStatusID == nil && !pendingAbsent && !authenticationRequired &&
            !recoveryRecordsUnreadable &&
            localPersistenceIssue == nil && !queuePersistenceFailed && !runRecoveryNoticeShown &&
            (error == nil || historyLoadFailurePending)
    }
    var automaticReconciliationDelaysNanoseconds: [UInt64] = [
        1_000_000_000, 2_000_000_000, 4_000_000_000,
        8_000_000_000, 15_000_000_000, 30_000_000_000, 60_000_000_000
    ]
    /// 历史 GET 因**网络类**原因失败，还欠一次成功的权威读取。
    ///
    /// 与 `uncertain` 严格分开：那个表示「POST 结果待核对」，这个只表示
    /// 「屏幕上的内容可能不是最新」。把两者混用会让一次超时锁死发送。
    var historyLoadFailurePending = false
    /// A bounded read-only follow-up after any STOP attempt with no verified
    /// terminal result. Polling never sends a second STOP or chat POST.
    var stopStatusPollTask: Task<Void, Never>?
    var stopStatusPollTicket: UUID?
    var stopStatusProbeInFlight = false
    var stopStatusProbeFailures = 0
    /// A 2xx response acknowledges the request, not completion. A 404/409 is
    /// a rejected request and must never be presented as a successful stop.
    var stopAcknowledged = false
    var stopRejectedStatusCode: Int?
    var stopStatusPollDelaysNanoseconds: [UInt64] = [
        1_000_000_000, 1_000_000_000, 1_000_000_000
    ]
    var stopStatusPollSteadyNanoseconds: UInt64 = 1_000_000_000
    var stopStatusPollOffscreenNanoseconds: UInt64 = 10_000_000_000
    var buffer: ChatTranscript {
        get { conversationStore.accumulator }
        set { conversationStore.accumulator = newValue }
        _modify { yield &conversationStore.accumulator }
    }
    var publishTask:Task<Void,Never>?
    var loadingOlder = false
    var lastEventID: String?
    var revision:UInt = 0
    var resumeRequested = false

    func runContext(for runID: String, generation: UInt) -> ChatRunContext {
        ChatRunContext(instanceScope: displayScope, sessionID: sessionID,
                       runID: runID, revision: generation)
    }

    func accepts(_ context: ChatRunContext) -> Bool {
        context.matches(instanceScope: displayScope, sessionID: sessionID,
                        runID: streamID, revision: revision, suspended: suspended)
    }
    /// A follow-up is queued by default; steering is an explicit user choice.
    @Published var sendMode: ChatSendMode = .queue
    /// Complete turns waiting behind the active response. A bounded list keeps
    /// follow-up work visible without allowing unbounded local memory growth.
    @Published private(set) var messageOutbox = MessageOutbox()
    @Published private(set) var latestAdmittedMessageID: String?
    func noteAdmittedMessage(_ turn: ChatQueuedTurn) {
        latestSubmissionFocus = ChatTurnFocusProof(localID: turn.localMessageID,
            historyEnd: turn.historyEnd, knownIDs: turn.knownIDs,
            text: turn.text, attachmentPaths: Set(turn.attachments.map(\.path)))
        latestAdmittedMessageID = turn.localMessageID
    }
    var queuedTurns: [ChatQueuedTurn] {
        messageOutbox.entries
    }
    var stageCleanupFailed: Bool { messageOutbox.stageCleanupFailed }
    var outboxStorageNeedsAttention: Bool { messageOutbox.storageNeedsAttention }
    var outboxStorageIssueText: String {
        if messageOutbox.stageCleanupFailed {
            return "消息已保存；本地附件暂存尚未清理，原始数据仍保留。"
        }
        if messageOutbox.attachmentOwnershipUnverified {
            return "本地恢复记录未完整读取，附件归属仍待验证。"
        }
        return "消息已保存；本地恢复记录需要重新验证。"
    }

    func commitOutboxSnapshot(_ next: [ChatQueuedTurn]) -> LocalStoreWriteResult {
        let result = messageOutbox.commit(next, to: draftStore)
        if result.succeeded { outboxAttachmentDelivery.retainReceipts(for: next) }
        return result
    }

    func failClosedOutboxEntryAfterPersistenceFailure(id: String) {
        messageOutbox.failClosedAfterPersistenceFailure(id: id)
    }

    /// The Outbox storage setter stays private to this type. Extensions use
    /// this owner-level transaction to reconcile stage files without
    /// conflating cleanup debt with unrelated durable-record health.
    @discardableResult
    func reconcileOutboxAttachmentStages(sessionID: String,
                                         to store: ChatDraftStore) -> LocalStoreWriteResult {
        guard store.supportsProtectedOutboxAttachments else { return .ok }
        return messageOutbox.reconcileAttachmentStages(sessionID: sessionID, to: store)
    }

    /// A normal history refresh can prove a failed queued POST was accepted.
    /// Remove its durable queue record at the same moment the local pending
    /// bubble is settled, so a later "retry" cannot replay the same turn.
    @discardableResult
    func acknowledgeDeliveredQueuedTurn(matching pending: PendingSend) -> Bool {
        guard !queueRecoveryUnreadable else { return false }
        let result = messageOutbox.acknowledgeDelivered(pending, in: draftStore)
        guard result.succeeded else {
            recordLocalWrite(result, record: .queuedTurns)
            outboxStorageHealth = .degraded(reason: result.failure?.rawValue ?? "diskWrite")
            pauseQueueForRecovery()
            return false
        }
        recordSuccessfulLocalWrite(record: .queuedTurns)
        if stageCleanupFailed {
            error = "已确认消息送达；本地附件暂存尚未清理，请重新验证队列写入。"
        }
        clearRecoveryPauseAfterQueueProof()
        return true
    }

    /// Runtime-only editor lease. No dispatch, reorder or delete while the
    /// user is editing a queued turn. It is not an implicit user-pause toggle.
    var queueEditingTurnID: String? {
        get { messageOutbox.editingTurnID }
        set { messageOutbox.editingTurnID = newValue }
    }
    /// Exactly one derived pause decision: user intent, recovery safety and
    /// verified persistence failure remain independent facts.
    var queueAutomaticDispatchPaused: Bool {
        pendingControlsAreIncomplete ||
            messageOutbox.automaticDispatchPaused(
                pausePersistenceFailed: localRecordIssues[.queuePause] != nil,
                deferringRunRecovery: canDeferOlderRunToServerFIFO)
    }
    var queueUserPaused: Bool {
        get { messageOutbox.userPaused }
        set { messageOutbox.userPaused = newValue }
    }
    var queueRecoveryPaused: Bool {
        get { pendingControlsAreIncomplete || messageOutbox.recoveryPaused }
        set { messageOutbox.recoveryPaused = newValue }
    }

    func pauseQueueForRecovery() {
        queueRecoveryPaused = true
    }

    /// A Run whose status expired is one retained execution receipt, not a
    /// lock over every later message. On a canonical Gateway the dispatcher
    /// verifies FIFO/idempotency before admitting a different key.
    func pauseQueueForRunRecovery() {
        if api.carriesRunSubmissionIdentity && api.separatesRunAndHistory {
            requestOutboxDispatch()
        } else {
            pauseQueueForRecovery()
        }
    }

    func resumeQueueAfterRecovery() {
        guard !recoveryOnly else { return }
        queueRecoveryPaused = false
    }
    /// First queued turn, retained for compatibility with the single-slot UI.
    var queuedText: String? { queuedTurns.first?.summary }
    /// A-11：排队内容序列化失败时置位。此时最新排队项只在内存里，
    /// 重启 App 会丢，界面需要明确告知而不是假装已经持久化。
    var queueSaveFailed: Bool {
        get { messageOutbox.saveFailed }
        set { messageOutbox.saveFailed = newValue }
    }
    /// P0：批量清空被拒绝时的原因（例如有消息正在提交）。
    ///
    /// 不静默丢弃在途记录，就必须让用户知道「为什么没清掉」，否则按钮点了
    /// 没反应会被当成卡死。成功清空时置回 nil。
    var queueClearRefusal: String? {
        get { messageOutbox.clearRefusal }
        set { messageOutbox.clearRefusal = newValue }
    }
    /// Sticky for this chat page: a verified local write failed at least once.
    /// The value contains only a category and timestamp, never content or IDs.
    @Published private(set) var localRecordIssues: [LocalDataRecord: LocalDataIssue] = [:]
    /// Aggregate by category for the compact presentation only. The exact
    /// record map is authoritative and never cleared by a different write.
    var localPersistenceIssues: [LocalDataKind: LocalDataIssue] {
        var result: [LocalDataKind: LocalDataIssue] = [:]
        for record in LocalDataRecord.allCases {
            if let issue = localRecordIssues[record], result[record.kind] == nil {
                result[record.kind] = issue
            }
        }
        return result
    }
    var localPersistenceIssue: LocalDataIssue? {
        LocalDataRecord.allCases.compactMap { localRecordIssues[$0] }.first
    }
    /// A file-write failure also feeds the legacy queue flag for the queue UI.
    /// Keep that derived mirror in sync so every entry point shows the same
    /// sticky state, including the composer and queue manager.
    var queuePersistenceFailed: Bool {
        queueRecoveryUnreadable || queueSaveFailed || localPersistenceIssues[.queue] != nil
    }
    @Published var sendingWhileRunning = false
    /// Data window for paged history. Kept independent from the mounted-host
    /// budget: pages are accepted or refused as a whole, never trimmed after
    /// prepending. Trimming the oldest rows right after inserting a page used to
    /// delete the very page just fetched while `olderOffset` still advanced.
    /// 冷启动预热窗口：从磁盘历史里只取最后 N 条先渲染。
    ///
    /// 与下面两个上限**语义不同、不是重复**：
    /// - `cachedWarmupMessages`（本常量，60）：冷启动首屏渲染窗口。只为「别在
    ///   第一次网络请求前挂上千个富文本行」，联网 GET 一到就被权威窗口替换。
    /// - `maxLoadedMessages`（2000）：**内存**数据窗口。分页累积的上限，超了拒收
    ///   整页（不是裁掉）。
    /// - `ChatHistoryStore.maxMessages`（1200）：**磁盘**保留窗口。决定下次冷启动
    ///   能预热多少。
    /// 三套各自独立，把任意两个合并都会破坏另一个的语义。
    static let cachedWarmupMessages = 60
    static let maxLoadedMessages = 2000
    /// Byte budget for the same window (ids + bodies + attachment references).
    static let maxLoadedBytes = 16 * 1024 * 1024
    /// 只有附件时服务端仍要求 message 非空；气泡里显示真实内容，正文用这个占位。
    /// 展示层用同一份定义判断是否隐藏，避免两处字符串漂移。
    static let attachmentOnlyText = ChatAttachmentPlaceholder.systemText
    @Published var pendingRecoveryUnreadable = false
    @Published private(set) var queueRecoveryUnreadable = false
    var recoveryRecordsUnreadable: Bool {
        pendingRecoveryUnreadable || activeRecoveryUnreadable || queueRecoveryUnreadable
    }

    /// Retry only the records that could not be read. Never overwrite a live
    /// in-memory receipt or treat undecodable bytes as an empty queue.
    @discardableResult
    func restoreUnreadableRecoveryRecords() -> Bool {
        guard recoveryRecordsUnreadable else { return true }
        guard !runtimeRetired, !submitting, !loading, !syncing, !running,
              !reconciling, let store = draftStore else { return false }
        if pendingRecoveryUnreadable, pendingSend == nil {
            let result = store.loadPending()
            if result.result.succeeded {
                if let data = result.value {
                    if let record = try? JSONDecoder().decode(PendingSend.self, from: data) {
                        pendingRecoveryUnreadable = false
                        messageOutbox.restorePending(record)
                    }
                } else { pendingRecoveryUnreadable = false }
            }
        }
        if activeRecoveryUnreadable, activeTurnRecovery == nil {
            let result = store.loadActiveRun()
            if result.result.succeeded {
                if let data = result.value {
                    if let record = try? JSONDecoder().decode(ActiveTurnRecovery.self, from: data) {
                        activeRecoveryUnreadable = false
                        activeTurnRecovery = record
                    }
                } else { activeRecoveryUnreadable = false }
            }
        }
        if queueRecoveryUnreadable, queuedTurns.isEmpty {
            let result = MessageOutbox.restore(from: store)
            if result.result.succeeded {
                if let restored = result.entries { restoreQueueSnapshot(restored) }
                queueRecoveryUnreadable = false
            }
        }
        reconcileAttachmentStagesIfRecoveryReadable()
        // An accessible file is not proof of remote absence or completion.
        // 只承认真正恢复出来的事实：坏掉的 pending 字节可能藏着一条已发出的 POST（B），
        // 坏掉的 active-run 记录可能藏着一个仍在服务端执行的 Run（A）；
        // 恢复出来的队列项若自己就是 `.uncertain`，那是「这条可能已经发出去」，
        // 同样属于 B。只有「队列里全是普通待发项」时才是纯读取降级（D）。
        let restoredUncertainTurn = queuedTurns.contains { $0.delivery == .uncertain && $0.steerRunID == nil }
        if pendingRecoveryUnreadable || pendingSend != nil || restoredUncertainTurn {
            submissionDisposition = .awaitingDecision
        } else if activeRecoveryUnreadable || activeTurnRecovery != nil {
            observedRun.observe(.unknown(runID: activeTurnRecovery?.runID))
        } else {
            historyFresh = false
        }
        pauseQueueForRecovery()
        if !recoveryRecordsUnreadable {
            notice = "已恢复本地记录，正在等待联网同步，不会自动重发。"
        }
        return !recoveryRecordsUnreadable
    }

    /// A successful recovery-record read makes the local attachment stage
    /// directory the only remaining ownership input. Reconcile it before the
    /// model observes the recovery as complete so an earlier, unknown-record
    /// constraint cannot outlive proof that the records and stages are readable.
    func reconcileAttachmentStagesIfRecoveryReadable() {
        guard !recoveryRecordsUnreadable, let store = draftStore else { return }
        _ = reconcileOutboxAttachmentStages(sessionID: sessionID, to: store)
    }

    private func restoreQueueSnapshot(_ turns: [ChatQueuedTurn]) {
        messageOutbox.restore(turns)
        // Do not treat a durable, never-submitted admission as a failed POST.
        if messageOutbox.requiresRecoveryPauseAfterRestore {
            pauseQueueForRecovery()
        }
    }

    /// Pending delivery evidence and unreadable recovery records are durable
    /// reasons for the Outbox to stay paused. Queue restoration owns only its
    /// own rows, so an empty queue cannot erase a pause owned by surviving
    /// PendingSend evidence after a failed retirement or cold restart.
    private func restoreDurableOutboxRecoveryPause() {
        guard pendingSend != nil || recoveryRecordsUnreadable else { return }
        pauseQueueForRecovery()
    }

    /// A crash can leave the keyed queue record committed just before its
    /// PendingSend record. Reconstruct the exact delivery evidence, not a
    /// new submission. An unrelated accepted or unreadable record owns priority.
    func restoreKeyedQueuedPendingIfNeeded() {
        guard !runtimeRetired, !submitting, !running, !recoveryRecordsUnreadable,
              pendingSend == nil, activeTurnRecovery == nil,
              let turn = queuedTurns.first, turn.delivery == .uncertain, turn.steerRunID == nil,
              let pending = PendingSend(queuedTurn: turn),
              let key = pending.submissionKey,
              RunSubmissionIdentity.valid(key) else { return }
        _ = preparePendingSubmission(pending)
        submissionDisposition = .awaitingDecision
        pauseQueueForRunRecovery()
    }

    func abandonUnreadablePending() {
        guard !submitting, !syncing, !loading else { return }
        let result = draftStore?.savePending(nil) ?? .ok
        guard result.succeeded else { recordLocalWrite(result, record: .pendingSend); return }
        pendingRecoveryUnreadable = false
        if pendingSend == nil { recordSuccessfulLocalWrite(record: .pendingSend) }
        reconcileAttachmentStagesIfRecoveryReadable()
        // 本地证据已被销毁，但 POST 可能已经到达服务端：仍按「结果未知」处理。
        submissionDisposition = .awaitingDecision
        notice = "已放弃损坏的本地记录，请同步消息后再发送。"
    }

    var pendingSend: PendingSend? {
        messageOutbox.pendingSend
    }

    #if !canImport(SwiftUI)
    func restoreAcceptedReceiptForTesting(_ receipt: ActiveTurnRecovery) {
        messageOutbox.restoreAccepted(receipt)
    }

    func restorePendingSendForTesting(_ pending: PendingSend) {
        messageOutbox.restorePending(pending)
    }
    #endif

    /// Submission has a single verified commit boundary, rather than a
    /// property observer write followed by a second identical disk write.
    @discardableResult
    func preparePendingSubmission(_ pending: PendingSend) -> LocalStoreWriteResult {
        guard !runtimeRetired, !pendingRecoveryUnreadable else {
            return .failed(pendingRecoveryUnreadable ? .corruptFile : .diskWrite)
        }
        // Hold the exact in-memory evidence before the verified write. If the
        // write fails, the pending row must still keep the composer locked and
        // offer an explicit persistence retry. No POST has left the device.
        messageOutbox.installPendingInMemory(pending)
        if messageOutbox.queueOwns(pending) { return .ok }
        let result = messageOutbox.persistPending(in: draftStore)
        recordPendingWrite(result)
        return result
    }

    func replaceAcceptedReceipt(_ receipt: ActiveTurnRecovery) -> LocalStoreWriteResult {
        let result = messageOutbox.replaceAccepted(receipt, in: draftStore)
        if result.succeeded { recordSuccessfulLocalWrite(record: .activeRun) }
        else { recordLocalWrite(result, record: .activeRun) }
        return result
    }

    @discardableResult
    func persistPendingSend() -> LocalStoreWriteResult {
        guard !runtimeRetired else { return .failed(.diskWrite) }
        guard !pendingRecoveryUnreadable else { return .failed(.corruptFile) }
        guard let draftStore else { return .ok }
        if let pendingSend, messageOutbox.queueOwns(pendingSend) { return .ok }
        let result = messageOutbox.persistPending(in: draftStore)
        recordPendingWrite(result)
        return result
    }

    private func recordPendingWrite(_ result: LocalStoreWriteResult) {
        if result.succeeded { recordSuccessfulLocalWrite(record: .pendingSend) }
        else { recordLocalWrite(result, record: .pendingSend) }
    }

    /// Retire pending evidence only after durable removal succeeds. No
    /// in-memory success is published if a protected file is inaccessible.
    @discardableResult
    func clearPendingSend(expectedID: String) -> Bool {
        guard !runtimeRetired, !pendingRecoveryUnreadable,
              pendingSend?.id == expectedID else { return false }
        let result = messageOutbox.clearPending(expectedID: expectedID, in: draftStore)
        guard result.succeeded else {
            recordLocalWrite(result, record: .pendingSend)
            outboxStorageHealth = .degraded(reason: result.failure?.rawValue ?? "diskWrite")
            pauseQueueForRecovery()
            return false
        }
        recordSuccessfulLocalWrite(record: .pendingSend)
        pendingHistoryWalk = nil
        pendingAbsent = false
        clearRecoveryPauseAfterQueueProof()
        return true
    }

    /// A persisted accepted receipt owns only its own queue and pending
    /// transaction. Retirement order preserves evidence across interruption.
    @discardableResult
    func settleAcceptedReceipt(_ receipt: ActiveTurnRecovery) -> Bool {
        guard !runtimeRetired, activeTurnRecovery == receipt else { return false }
        let settlement = messageOutbox.settleAccepted(receipt, in: draftStore)
        guard settlement.result.succeeded else {
            if let failedRecord = settlement.failedRecord { recordLocalWrite(settlement.result, record: failedRecord) }
            outboxStorageHealth = .degraded(reason: settlement.result.failure?.rawValue ?? "diskWrite")
            pauseQueueForRecovery()
            return false
        }
        outboxAttachmentDelivery.retainReceipts(for: queuedTurns)
        recordSuccessfulLocalWrite(record: .pendingSend)
        if receipt.queuedTurnID != nil { recordSuccessfulLocalWrite(record: .queuedTurns) }
        pendingHistoryWalk = nil
        pendingAbsent = false
        return true
    }

    /// Write the accepted-run receipt BEFORE deleting the pre-POST PendingSend.
    /// On failure keep PendingSend durable and suppress automatic queue dispatch.
    @discardableResult
    func rememberAcceptedTurn(runID: String, text: String,
                              attachments: [ChatAttachmentPayload],
                              knownIDs: Set<String>,
                              pendingSend: PendingSend,
                              command: ChatSlashCommand.Match?) -> Bool {
        guard !runtimeRetired else { return false }
        // PendingSend owns the immutable pre-POST boundary until the accepted
        // receipt replaces it. Reading only the receipt here made the newly
        // created recovery record permanently unable to prove completion.
        let boundary = pendingSend.historyEnd
        let receipt = messageOutbox.acceptedReceipt(runID: runID, historyEnd: boundary,
            knownIDs: knownIDs, text: text, attachments: attachments,
            pendingSend: pendingSend, command: command)
        let result = messageOutbox.replaceAccepted(receipt, in: draftStore)
        guard result.succeeded else {
            recordLocalWrite(result, record: .activeRun)
            return false
        }
        recordSuccessfulLocalWrite(record: .activeRun)
        return true
    }

    /// Only an exact, already accepted Run can gain terminal evidence.
    /// A conflicting status or failed durable write must not unlock sending.
    @discardableResult
    func rememberTerminalStatus(runID: String, outcome: RunTerminalStatus,
                                explicitlyEmptyReply: Bool = false) -> Bool {
        guard !runtimeRetired else { return false }
        guard var receipt = activeTurnRecovery else { return true }
        guard receipt.runID == runID else { return false }
        if let previous = receipt.terminalStatus {
            guard previous == outcome else { return false }
            if !explicitlyEmptyReply || receipt.terminalAllowsEmptyReply == true { return true }
        }
        receipt.terminalStatus = outcome
        if outcome == .completed && explicitlyEmptyReply { receipt.terminalAllowsEmptyReply = true }
        let result = messageOutbox.replaceAccepted(receipt, in: draftStore)
        guard result.succeeded else {
            recordLocalWrite(result, record: .activeRun)
            return false
        }
        recordSuccessfulLocalWrite(record: .activeRun)
        return true
    }

    /// Read every independent archive. Invalid siblings remain on disk and
    /// do not erase readable replies or establish execution facts.
    private func restoreArchivedRunReplies() {
        guard let store = draftStore else { return }
        let restored = conversationStore.restoreArchives(from: store, scope: displayScope, sessionID: sessionID)
        if !restored.succeeded {
            recordLocalWrite(restored, record: .runArchive)
        } else {
            recordSuccessfulLocalWrite(record: .runArchive)
        }
        if !archivedRunReplies.isEmpty { flush() }
    }

    /// Handoff before retiring the active receipt or checkpoint. A later
    /// history read must never be the only remaining copy of the reply.
    func archiveTerminalRun(_ receipt: ActiveTurnRecovery, output: String? = nil,
                            userConfirmedEnded: Bool = false) -> Bool {
        guard !runtimeRetired, activeTurnRecovery == receipt,
              let store = draftStore else { return false }
        let outcome = receipt.terminalStatus
        guard outcome != nil || (userConfirmedEnded &&
            api.wasMissingRunReleased(sessionID: sessionID, runID: receipt.runID)) else { return false }
        let result = conversationStore.persistTerminalReply(for: receipt, scope: displayScope,
            sessionID: sessionID, output: output ?? api.runTerminalOutput(sessionID: sessionID, runID: receipt.runID),
            userConfirmedEnded: userConfirmedEnded, to: store)
        return recordArchiveWriteResult(result, store: store)
    }

    /// Persist content proof before retiring a receipt whose Run status is no
    /// longer available. This is not a terminal status and cannot replay a POST.
    func archiveHistorySettledRun(_ receipt: ActiveTurnRecovery,
                                  pages: [ChatSnapshot],
                                  proof: HistoryContentSettlement) -> Bool {
        guard !runtimeRetired, activeTurnRecovery == receipt,
              receipt.terminalStatus == nil,
              pages.first?.sessionID == sessionID,
              let store = draftStore else { return false }
        let result = conversationStore.persistHistorySettledReply(for: receipt, pages: pages,
            proof: proof, scope: displayScope, sessionID: sessionID, to: store)
        return recordArchiveWriteResult(result, store: store)
    }

    func archiveObservedTerminalRun(runID: String, outcome: RunTerminalStatus,
                                    output: String?) -> Bool {
        guard !runtimeRetired, activeTurnRecovery == nil, pendingSend == nil,
              streamID == runID, observedRun == .settled(runID: runID, outcome: outcome),
              let store = draftStore else { return false }
        let result = conversationStore.persistObservedTerminalReply(runID: runID, outcome: outcome,
            scope: displayScope, sessionID: sessionID,
            output: output ?? api.runTerminalOutput(sessionID: sessionID, runID: runID), to: store)
        return recordArchiveWriteResult(result, store: store)
    }

    private func recordArchiveWriteResult(_ result: LocalStoreWriteResult, store: ChatDraftStore) -> Bool {
        guard result.succeeded else {
            recordLocalWrite(result, record: .runArchive)
            return false
        }
        // A successful new sibling must not acknowledge a corrupt older one.
        if localRecordIssues[.runArchive] != nil &&
            conversationStore.archivesAreReadable(from: store, scope: displayScope, sessionID: sessionID) {
            recordSuccessfulLocalWrite(record: .runArchive)
        }
        return true
    }

    /// Remove only copies proven present in canonical, contiguous history.
    /// If association or durable removal fails, keep the independent archive.
    func retireSynchronizedArchives(in snapshot: ChatSnapshot) {
        guard snapshot.sessionID == sessionID, !runtimeRetired, let store = draftStore,
              !archivedRunReplies.isEmpty else { return }
        let result = conversationStore.retireRepresentedArchives(in: snapshot,
            excludingRunID: activeTurnRecovery?.runID, from: store)
        if !result.succeeded { recordLocalWrite(result, record: .runArchive) }
    }

    /// A clear is authoritative only after its protected-file removal succeeds.
    /// Failed removal must not silently erase recovery evidence from memory.
    @discardableResult
    func clearAcceptedTurnRecovery() -> Bool {
        guard !runtimeRetired else { return false }
        guard let receipt = activeTurnRecovery else { return true }
        guard settleAcceptedReceipt(receipt) else {
            // 退休失败：受理证据还在磁盘上，写不下/删不掉就是存储降级。
            outboxStorageHealth = .degraded(reason: "receiptUnretired")
            pauseQueueForRecovery()
            return false
        }
        cancelCheckpointEncoding()
        activeRunProbeTask?.cancel()
        activeRunProbeTask = nil
        activeRunProbeRunID = nil
        activeRunProbeTicket = nil
        let result = messageOutbox.clearAccepted(expected: receipt, in: draftStore)
        guard result.succeeded else {
            recordLocalWrite(result, record: .activeRun)
            outboxStorageHealth = .degraded(reason: result.failure?.rawValue ?? "diskWrite")
            return false
        }
        recordSuccessfulLocalWrite(record: .activeRun)
        acceptedHistoryWalk = nil
        _ = draftStore?.saveCheckpoint(nil)
        return true
    }

    /// Explicit user override, never called by automatic retry or queue flush.
    /// Keep the queue paused and require a fresh authoritative GET afterwards.
    var canConfirmEndedRunLocally: Bool {
        guard canBeginExplicitRecovery else { return false }
        guard let runID = activeTurnRecovery?.runID ?? unavailableRunStatusID,
              streamID == nil || streamID == runID else { return false }
        if let pending = pendingSend {
            guard let receipt = activeTurnRecovery,
                  receipt.pendingSendID == pending.id,
                  receipt.submissionKey == pending.submissionKey else { return false }
        }
        return activeTurnRecovery?.terminalStatus != nil || unavailableRunStatusID == runID
    }

    private var canBeginExplicitRecovery: Bool {
        !runtimeRetired && !recoveryOnly && !suspended && !authenticationRequired &&
            !submitting && !loading && !syncing && !running && !reconciling &&
            !loadingOlder && !stopping && !recoveryRecordsUnreadable &&
            pendingApprovals.isEmpty && pendingClarifies.isEmpty
    }

    var pendingDeliveryIsVerified: Bool {
        guard activeTurnRecovery == nil, let pending = pendingSend,
              pending.submissionKey != nil, let head = latestRecoverySnapshot,
              head.sessionID == sessionID, !head.readOnly,
              head.activeRunEvidence == .absent, unavailableRunStatusID == nil else { return false }
        if pending.deliveryEvidence(in: [head]) == .delivered { return true }
        return pendingHistoryWalk.map {
            $0.ownerID == pending.id && $0.boundary == pending.historyEnd &&
                $0.knownIDs == pending.knownIDs && $0.text == pending.text &&
                $0.attachmentPaths == Set(pending.attachments.map(\.path)) &&
                $0.matchesHead(head) && $0.provesPendingDelivery
        } == true
    }

    var pendingEndConfirmation: PendingSend.EndConfirmation? {
        guard canBeginExplicitRecovery, streamID == nil, activeTurnRecovery == nil,
              unavailableRunStatusID == nil, let pending = pendingSend,
              let head = latestRecoverySnapshot, head.sessionID == sessionID,
              !buffer.messages.contains(where: { $0.id.hasPrefix("streaming:") }) else { return nil }
        if pendingDeliveryIsVerified {
            return PendingSend.EndConfirmation(pending: pending, candidate: nil)
        }
        guard api.separatesRunAndHistory,
              let candidate = pending.replyCandidateForConfirmation(in: head) else { return nil }
        return PendingSend.EndConfirmation(pending: pending, candidate: candidate)
    }

    var canConfirmPendingEndedLocally: Bool { pendingEndConfirmation != nil }

    private func beginExplicitRecovery() -> UInt? {
        guard canBeginExplicitRecovery else { return nil }
        // Fence old GET callbacks and timers before the user-owned operation.
        revision &+= 1
        automaticReconciliationTask?.cancel()
        automaticReconciliationTask = nil
        automaticReconciliationTicket = nil
        automaticReconciliationWaiting = false
        automaticRecoveryQuiet = false
        activeRunProbeTask?.cancel()
        activeRunProbeTask = nil
        activeRunProbeRunID = nil
        activeRunProbeTicket = nil
        reconciling = true
        pauseQueueForRecovery()
        setQueueAutomaticDispatchPaused(true)
        guard localRecordIssues[.queuePause] == nil else {
            reconciling = false
            scheduleAutomaticReconciliation()
            return nil
        }
        return revision
    }

    private func finishExplicitRecovery(generation: UInt) {
        if revision == generation {
            reconciling = false
            clearRecoveryPauseAfterQueueProof()
        }
        if uncertain { scheduleAutomaticReconciliation() }
    }

    /// The original keyed POST is never replayed. The person confirms that
    /// the matching server-side request ended. A legacy history candidate is
    /// only a reference for that decision, not a derived Run receipt.
    func confirmDeliveredPendingEndedLocally(
        expected: PendingSend.EndConfirmation? = nil
    ) async -> Bool {
        guard let confirmation = pendingEndConfirmation,
              expected == nil || expected == confirmation,
              let head = latestRecoverySnapshot,
              let generation = beginExplicitRecovery() else { return false }
        let pending = confirmation.pending
        defer { finishExplicitRecovery(generation: generation) }
        do {
            let fresh = try await readDeliveryEvidenceHead()
            guard revision == generation, !runtimeRetired, !suspended, !Task.isCancelled,
                  pendingSend == pending, activeTurnRecovery == nil,
                  fresh.sessionID == sessionID, !fresh.readOnly,
                  fresh.activeRunEvidence == .absent, fresh.olderOffset == head.olderOffset,
                  fresh.rawMessageEndIndex == head.rawMessageEndIndex,
                  fresh.messages == head.messages, fresh.tools == head.tools else {
                notice = "历史或任务状态已变化，未解除发送限制。"
                return false
            }
            guard acknowledgeDeliveredQueuedTurn(matching: pending),
                  clearPendingSend(expectedID: pending.id) else { return false }
            settleAcceptedAttachments(pending.attachments.map(\.path))
            if pending.queuedTurnID == nil { clearOriginalDraft(pending.composerText) }
            buffer.terminal = false
            try applySnapshot(fresh, preserveLoadedOlder: true)
            // The user has confirmed execution ended after reviewing stable
            // server history. Retire this pending record without inventing a Run.
            observedRun = .none
            submissionDisposition = OutboxDeliveryDisposition.none
            historyFresh = !recoveryRecordsUnreadable
            error = nil
            notice = "已按你的确认恢复原会话。原消息未重发，队列保持暂停。"
            return !uncertain
        } catch {
            if revision == generation && !runtimeRetired && !suspended {
                if !handleAuthenticationFailure(error) {
                    // 一次核对 GET 失败只说明历史没追上，不是发送锁。
                    historyFresh = false
                }
            }
            return false
        }
    }

    /// Explicit external confirmation only. Never scheduled by polling.
    /// The backend must reject live/ambiguous identities; retain the local
    /// accepted receipt until a fresh canonical history window is readable.
    func confirmEndedRunLocally() async -> Bool {
        guard canConfirmEndedRunLocally,
              let runID = activeTurnRecovery?.runID ?? unavailableRunStatusID else { return false }
        let receipt = activeTurnRecovery
        guard let generation = beginExplicitRecovery() else { return false }
        defer { finishExplicitRecovery(generation: generation) }
        do {
            if api.separatesRunAndHistory, let receipt, draftStore != nil {
                // Explicit confirmation is about execution, not whether the
                // last page already contains every rendered token.
                if let outcome = receipt.terminalStatus {
                    return finalizeArchivedRun(runID: runID, outcome: outcome)
                }
                guard try await api.releaseMissingRunAfterUserConfirmation(sessionID: sessionID, runID: runID),
                      generation == revision, !runtimeRetired, !suspended,
                      !Task.isCancelled, activeTurnRecovery == receipt else {
                    notice = "服务端可能仍在处理上一条消息，新消息可以先保存。"
                    return false
                }
                return finalizeArchivedRun(runID: runID, outcome: nil, userConfirmedEnded: true)
            }
            let history = try await readDeliveryEvidenceHead()
            guard revision == generation, !runtimeRetired, !suspended, !Task.isCancelled,
                  activeTurnRecovery == receipt, history.sessionID == sessionID,
                  !history.readOnly, history.activeStreamID == nil,
                  history.activeRunEvidence == .absent || history.unavailableRunID == runID else { return false }
            // Never erase streamed text that has not yet appeared in the
            // server transcript. The user can still copy it or use new chat.
            let streamed = buffer.messages.filter { $0.role == "assistant" && $0.id.hasPrefix("streaming:") }
            // One old identical message must not satisfy several streamed
            // segments. Match each in order, within this receipt's fresh rows.
            let freshAnswers = history.messages.filter { row in
                guard row.role == "assistant", let boundary = receipt?.historyEnd,
                      let index = row.sourceIndex, index >= boundary else { return false }
                return receipt?.knownIDs.contains(row.id) == false
            }
            var answerCursor = freshAnswers.startIndex
            let allStreamedSaved = streamed.allSatisfy { row in
                guard let index = freshAnswers[answerCursor...].firstIndex(where: {
                    $0.content == row.content && $0.attachmentPaths == row.attachmentPaths
                }) else { return false }
                answerCursor = freshAnswers.index(after: index)
                return true
            }
            guard allStreamedSaved else {
                notice = "最后的回复尚未出现在服务端历史，已保留当前内容；可先复制回复或新建会话。"
                return false
            }
            if receipt?.terminalStatus == nil {
                guard try await api.releaseMissingRunAfterUserConfirmation(sessionID: sessionID, runID: runID) else {
                    notice = "服务端仍可能在运行，未解除发送限制。"
                    return false
                }
            }
            guard revision == generation, !runtimeRetired, !suspended, !Task.isCancelled,
                  activeTurnRecovery == receipt else { return false }
            let fresh = try await readDeliveryEvidenceHead()
            guard revision == generation, !runtimeRetired, !suspended, !Task.isCancelled,
                  activeTurnRecovery == receipt, fresh.sessionID == sessionID,
                  !fresh.readOnly, fresh.activeRunEvidence == .absent,
                  fresh.activeStreamID == nil,
                  fresh.olderOffset == history.olderOffset,
                  fresh.rawMessageEndIndex == history.rawMessageEndIndex,
                  fresh.messages == history.messages, fresh.tools == history.tools else {
                notice = "历史或任务状态发生变化，已保留恢复记录。请重新确认。"
                return false
            }
            guard clearAcceptedTurnRecovery() else { return false }
            // The user acknowledged the old execution externally; this is
            // NOT a fabricated RunTerminalStatus or a replay authorization.
            streamID = nil
            lastEventID = nil
            buffer.terminal = false
            try applySnapshot(fresh, preserveLoadedOlder: true)
            acceptedHistoryWalk = nil
            pendingHistoryWalk = nil
            reapedTransportRunID = nil
            unavailableRunStatusID = nil
            // 权威历史已证明没有在跑的 Run；这不是伪造终态，只是「没有 Run」。
            observedRun = .none
            submissionDisposition = pendingSend != nil ? .awaitingDecision : OutboxDeliveryDisposition.none
            historyFresh = !recoveryRecordsUnreadable
            error = nil
            if !uncertain {
                automaticReconciliationTask?.cancel()
                automaticReconciliationTask = nil
                automaticReconciliationTicket = nil
                automaticReconciliationWaiting = false
                automaticRecoveryQuiet = false
                notice = "已按你的确认恢复原会话。旧任务未重发，队列保持暂停。"
            }
            return !uncertain
        } catch {
            if revision == generation && !runtimeRetired && !suspended {
                if !handleAuthenticationFailure(error) {
                    historyFresh = false
                    notice = "同步未完成，原消息和恢复记录已保留。"
                }
            }
            return false
        }
    }

    func abandonUnreadableActiveRecovery() {
        guard !submitting, !loading, !syncing, !running, !reconciling else { return }
        let result = draftStore?.saveActiveRun(nil) ?? .ok
        guard result.succeeded else { recordLocalWrite(result, record: .activeRun); return }
        activeRecoveryUnreadable = false
        recordSuccessfulLocalWrite(record: .activeRun)
        reconcileAttachmentStagesIfRecoveryReadable()
        pauseQueueForRecovery()
        // 记录被销毁 = 再也无法证明那个 Run 是否还在服务端跑。
        observedRun.observe(.unknown(runID: activeTurnRecovery?.runID))
        notice = "已放弃损坏的任务记录，请同步消息；不会自动重发或继续队列。"
    }

    // The start API returns a stream ID, not a canonical user-message receipt,
    // so the server row is identified afterwards from the authoritative window.
    // The match must be UNIQUE: two equally plausible rows mean no binding, and
    // the text stays visible. Nothing is inferred from time or ordering.

    /// 一次「空正文 + 附件」发送的确认条件。发送时记下，快照到达后消费一次。
    struct PlaceholderCandidate {
        let localID: String
        /// 本次 POST 之前的原始历史边界；只有它之后的新行才可能是这次发送。
        let historyEnd: Int?
        /// 发送前已存在的消息 ID，用来排除旧回声。
        let knownIDs: Set<String>
        let text: String
        let attachmentPaths: Set<String>
    }
    var placeholderCandidates: [PlaceholderCandidate] = []

    /// Network mutations share one safety check. This never controls local
    /// message acceptance or the composer: an unresolved receipt is a
    /// delivery constraint, not a restriction on the next user's input.
    private var networkMutationSafe: Bool {
        let mayDeferOlderRun = canDeferOlderRunToServerFIFO
        let keyedGatewayAdmission = api.carriesRunSubmissionIdentity &&
            api.separatesRunAndHistory
        return !readOnly && !runtimeRetired && !suspended && !authenticationRequired &&
            (conversationStore.executionAuthorityVerified || keyedGatewayAdmission) &&
            !messageOutbox.blocksLocalNetworkMutation &&
            !recoveryRecordsUnreadable &&
            (mayDeferOlderRun || !messageOutbox.hasUnresolvedDelivery) &&
            (mayDeferOlderRun || !observedRun.isUnknown) &&
            (mayDeferOlderRun ||
                !queuedTurns.contains(where: { $0.needsReconcile && $0.submissionKey != nil })) &&
            (mayDeferOlderRun || activeTurnRecovery == nil || running)
    }

    /// This permits a later, different idempotency key to proceed. It never
    /// grants replay of the older key and is unavailable until the current
    /// deployment proves canonical FIFO and durable idempotency.
    var canDeferOlderRunToServerFIFO: Bool {
        api.carriesRunSubmissionIdentity && api.separatesRunAndHistory &&
            serverFIFOAdmissionVerified && !pendingControlsAreIncomplete
    }

    func refreshServerFIFOAuthority() {
        guard api.carriesRunSubmissionIdentity, api.separatesRunAndHistory,
              !serverFIFOAdmissionVerified, serverFIFOAuthorityTask == nil,
              !runtimeRetired, !suspended else { return }
        serverFIFOAuthorityTask = Task { [weak self] in
            guard let self else { return }
            let verified = await self.api.verifiesServerFIFOAdmission()
            guard !self.runtimeRetired else { return }
            self.serverFIFOAuthorityTask = nil
            guard verified, !Task.isCancelled else { return }
            self.serverFIFOAdmissionVerified = true
            self.requestOutboxDispatch()
        }
    }

    var canSend: Bool {
        !recoveryOnly && networkMutationSafe && !observedRun.isActive &&
            !reconciling && pendingSend == nil && !sendingWhileRunning && dispatchIdle
    }

    var canAcceptMessage: Bool {
        !runtimeRetired && !recoveryOnly && !draftRecoveryUnreadable && !queueRecoveryUnreadable
    }

    var canSendWhileRunning: Bool {
        guard !recoveryOnly, networkMutationSafe, !reconciling,
              pendingSend == nil, !sendingWhileRunning else { return false }
        if case .streaming = streamActivity { return true }
        return false
    }

    /// Retry is available after positive absence proof, or for a durable exact
    /// request whose original submission key can be replayed safely.
    var canResendPending: Bool {
        guard !runtimeRetired, !recoveryOnly, !loading, !syncing, !reconciling,
              !submitting, !stopping, dispatchIdle, let pending = pendingSend else {
            return false
        }
        if pendingAbsent {
            return networkMutationSafe && !observedRun.isActive
        }
        guard outboxStorageHealth == .ok, !messageOutbox.attachmentOwnershipUnverified,
              !recoveryRecordsUnreadable, localPersistenceIssue == nil,
              !messageOutbox.stageCleanupBlocksNetworkMutation else {
            return false
        }
        return exactKeyedReplayTurn(for: pending) != nil
    }

    /// One in-memory Outbox row must still equal the exact request reserved
    /// before the ambiguous POST. Text matching alone never grants replay.
    func exactKeyedReplayTurn(for pending: PendingSend) -> ChatQueuedTurn? {
        guard activeTurnRecovery == nil, streamID == nil, !observedRun.isActive,
              !running, let id = pending.queuedTurnID,
              let key = pending.submissionKey, RunSubmissionIdentity.valid(key),
              let row = queuedTurns.first(where: { $0.id == id }),
              row.delivery == .uncertain,
              row.steerRunID == nil, row.acceptedRunID == nil,
              row.stagedAttachments.isEmpty,
              row.localMessageID == pending.id,
              row.submittedAt == pending.createdAt,
              row.submissionKey == key,
              row.text == pending.text,
              row.attachments == pending.attachments,
              row.composerText == pending.composerText,
              row.origin == pending.origin,
              row.admittedReasoningEffort == pending.reasoningEffort else {
            return nil
        }
        return row
    }

    var hasPendingSend: Bool { pendingSend != nil }

    /// Apply the exact identity acknowledged by a model-change request. A
    /// provider-only change does not change SessionSummary.model's string.
    func setConfirmedModel(_ model: String, provider: String?) {
        if sessionModel != model || sessionProvider != provider {
            chooseReasoningEffort(nil)
        }
        sessionModel = model
        sessionProvider = provider
    }

    /// Product presentation is distinct from safety facts. Long routine GET
    /// recovery remains compact; a pending original POST or damaged record
    /// always stays visible when user action may be needed.
    var presentationState: SessionPresentationState {
        let persistence = localPersistenceIssue != nil || queuePersistenceFailed ||
            outboxStorageNeedsAttention
        let requiresAction = authenticationRequired || pendingAbsent || unavailableRunStatusID != nil ||
            !pendingApprovals.isEmpty || !pendingClarifies.isEmpty ||
            recoveryRecordsUnreadable ||
            persistence || runRecoveryNoticeShown ||
            (hasPendingSend && !submitting && activeTurnRecovery == nil)
        let currentActivity = activity
        let verification = uncertain || (hasPendingSend && !submitting) ||
            currentActivity == .needsVerification || recoveryRecordsUnreadable ||
            runRecoveryNoticeShown
        // After the quiet grace period show the real actionable state, not
        // a permanent spinner simply because a read-only timer still exists.
        let recovery = hidesRoutineRecoveryNotice
        return SessionPresentationState(activity: currentActivity,
            transcriptAvailable: !transcript.messages.isEmpty,
            routineRecovery: recovery, requiresAction: requiresAction,
            verificationPending: verification, errorPresent: error != nil,
            warningPresent: error != nil || verification || persistence,
            notice: notice)
    }

    /// 界面状态。优先级即顺序，与重构前逐条一致（既有断言依赖这个顺序）。
    /// 相位只回答「在做什么」，正交事实（登录失效/暂停/核对）由这里按优先级
    /// 覆盖——它们能盖过相位，因为对用户来说它们是更强的信息。
    var activity: ChatActivity {
        if authenticationRequired { return .needsLogin }
        if stopping { return .stopping }
        if submitting { return .sending }
        if suspended { return .suspended }
        if case .cached(_, let syncing) = historyReadActivity { return .cached(syncing: syncing) }
        if loading { return .loading }
        if reconnecting { return .reconnecting }
        if reconciling { return .verifying }
        if syncing { return .syncing }
        if uncertain || recoveryRecordsUnreadable ||
            pendingSend != nil || (activeTurnRecovery != nil && !running) {
            return .needsVerification
        }
        if readOnly { return .readOnly }
        if case .streaming(let connected) = streamActivity {
            // A live turn outranks a leftover error string: the stream may still
            // recover, and "操作未完成" would contradict the running spinner.
            if !connected { return .connecting }
            if let runID = streamID {
                if pendingApprovals.contains(where: { $0.runID == runID }) { return .waitingForApproval }
                if pendingClarifies.contains(where: { $0.runID == runID }) { return .waitingForClarify }
            }
            let active = ChatActivity.activeToolIDs(messages: buffer.messages, tools: buffer.tools)
            if let tool = buffer.tools.last(where: { active.contains($0.id) }) { return .tool(tool.name) }
            return .replying
        }
        if error != nil { return .failed }
        return .ready
    }

    /// 实例 + 账号作用域，仅用于本机「纯图占位」标记；空串表示不记录（测试或未接线）。
    let displayScope: String

    init(sessionID:String,api:NativeChatService,draftStore:ChatDraftStore? = nil,
         historyStore:ChatHistoryStore? = nil, displayScope:String = "") {
        self.sessionID = sessionID
        self.api = api
        self.draftStore = draftStore
        self.historyStore = historyStore
        self.displayScope = displayScope
        // Display ownership survives a cold launch even before the first
        // canonical history page arrives. This is presentation-only; the
        // receipt's execution authority is still verified below.
        let initialActiveRun = draftStore?.loadActiveRun()
        messageOutbox.acceptedReceipt = initialActiveRun?.value
            .flatMap { try? JSONDecoder().decode(ActiveTurnRecovery.self, from: $0) }
        if api.supportsReasoningEffort {
            requestedReasoningEffort = ReasoningEffortPolicy.validated(
                UserDefaults.standard.string(forKey:
                    ReasoningEffortPolicy.preferenceKey(scope: displayScope, sessionID: sessionID)))
        }
        let loadedDraft = draftStore?.loadDraftResult()
        self.draft = loadedDraft?.value ?? ""
        if let issue = loadedDraft?.result.failure {
            draftRecoveryUnreadable = true
            localRecordIssues[.draft] = LocalDataIssue(kind: .draft, failure: issue, observedAt: Date())
            recordRuntimeLog(.warning, "local-store",
                "persistence degraded kind=draft reason=\(issue.rawValue)")
        }
        let restored = draftStore?.loadPending()
        if let data = restored?.value {
            if let pending = try? JSONDecoder().decode(PendingSend.self, from: data) {
                messageOutbox.restorePending(pending)
                submissionDisposition = .awaitingDecision
                let acceptedOwnsPending = messageOutbox.acceptedReceipt.map { receipt in
                    receipt.submissionKey == pending.submissionKey &&
                        (receipt.pendingSendID == pending.id ||
                         (pending.queuedTurnID != nil &&
                          receipt.queuedTurnID == pending.queuedTurnID))
                } ?? false
                if pending.hiddenFromTranscript != true && !acceptedOwnsPending {
                    buffer.messages = [ChatMessage(id: pending.id, role: "user", content: pending.text,
                        timestamp: pending.createdAt, sourceIndex: nil,
                        attachmentPaths: pending.attachments.map(\.path), delivery: .unconfirmed)]
                    transcript = buffer
                }
                notice = "上次消息尚未确认送达，不会自动重发。"
            } else {
                // 坏字节里可能藏着一条未结算的 POST：保守按 B 处理。
                submissionDisposition = .awaitingDecision
                pendingRecoveryUnreadable = true
                localRecordIssues[.pendingSend] = LocalDataIssue(kind: .queue, failure: .corruptFile, observedAt: Date())
            }
        } else if let failure = restored?.result.failure {
            pendingRecoveryUnreadable = true
            // 读失败同样可能藏着一条已发出的 POST（B/D 混合，按保守的 B 处理）。
            submissionDisposition = .awaitingDecision
            localRecordIssues[.pendingSend] = LocalDataIssue(kind: .queue, failure: failure, observedAt: Date())
        }
        if let data = initialActiveRun?.value {
            if let receipt = try? JSONDecoder().decode(ActiveTurnRecovery.self, from: data) {
                activeTurnRecovery = receipt
                if let outcome = receipt.terminalStatus {
                    observedRun.observe(.settled(runID: receipt.runID, outcome: outcome))
                } else {
                    observedRun.observe(.unknown(runID: receipt.runID))
                }
                if pendingSend == nil {
                    notice = "正在恢复上次回复，不会重复发送消息。"
                }
            } else {
                activeRecoveryUnreadable = true
                // 坏记录可能藏着一个仍在跑的 Run：A/D 混合，按 A 处理。
                observedRun.observe(.unknown(runID: activeTurnRecovery?.runID))
                localRecordIssues[.activeRun] = LocalDataIssue(
                    kind: .runRecovery, failure: .corruptFile, observedAt: Date())
            }
        } else if let failure = initialActiveRun?.result.failure {
            activeRecoveryUnreadable = true
            // 读失败同样可能藏着一个仍在跑的 Run：A/D 混合，按 A 处理。
            observedRun.observe(.unknown(runID: activeTurnRecovery?.runID))
            localRecordIssues[.activeRun] = LocalDataIssue(
                kind: .runRecovery, failure: failure, observedAt: Date())
        }
        if pendingSend == nil, activeTurnRecovery == nil,
           let data = draftStore?.loadRunOutcome().value,
           let record = try? JSONDecoder().decode(RunFinalizedRecord.self, from: data),
           record.scope == displayScope, record.sessionID == sessionID {
            lastFinalizedRecord = record
        }
        restoreArchivedRunReplies()
        queueUserPaused = draftStore?.loadQueueUserPaused() ?? false
        let loadedQueue = MessageOutbox.restore(from: draftStore)
        if let restored = loadedQueue.entries {
            restoreQueueSnapshot(restored)
        } else if !loadedQueue.result.succeeded {
            queueRecoveryUnreadable = true
            // 队列文件坏 ≠ 有未结算的 POST：只记历史新鲜度，队列闸门由 queuePersistenceFailed 单独管。
            historyFresh = false
            pauseQueueForRecovery()
            recordLocalWrite(.failed(loadedQueue.result.failure ?? .corruptFile), kind: .queue)
        }
        restoreDurableOutboxRecoveryPause()
        if let store = draftStore, store.supportsProtectedOutboxAttachments {
            if recoveryRecordsUnreadable {
                messageOutbox.markAttachmentOwnershipUnverified()
                pauseQueueForRecovery()
            } else {
                let result = messageOutbox.reconcileAttachmentStages(sessionID: sessionID, to: store)
                if !result.succeeded && messageOutbox.stageCleanupBlocksNetworkMutation {
                    pauseQueueForRecovery()
                }
            }
        }
    }

    /// Record only the failure category and time. Message text, identifiers,
    /// endpoints and paths never enter this state or its diagnostics.
    func recordLocalWrite(_ result: LocalStoreWriteResult?,
                          kind: LocalDataKind, observedAt: Date = Date()) {
        recordLocalWrite(result, record: .primary(for: kind), observedAt: observedAt)
    }

    func recordLocalWrite(_ result: LocalStoreWriteResult?, record: LocalDataRecord,
                          observedAt: Date = Date()) {
        guard let failure = result?.failure else { return }
        localRecordIssues[record] = LocalDataIssue(kind: record.kind, failure: failure, observedAt: observedAt)
        if record == .queuedTurns { queueSaveFailed = true }
        recordRuntimeLog(.warning, "local-store",
            "persistence degraded record=\(record.rawValue) reason=\(failure.rawValue)")
    }

    /// A successful explicit retry for the same data kind clears only that
    /// kind's sticky issue. Ordinary typing does not call this: an earlier
    /// failed write remains visible until the recovery center proves recovery.
    func recordVerifiedLocalRetry(_ result: LocalStoreWriteResult, kind: LocalDataKind) {
        if result.succeeded {
            recordSuccessfulLocalWrite(kind: kind)
        } else {
            recordLocalWrite(result, kind: kind)
        }
    }

    /// A successful ordinary write for this kind clears a previous issue of
    /// that kind. Other kinds remain independent. The composer calls this only
    /// after a verified write; a model-side no-op save is not evidence of a
    /// durable write.
    func recordSuccessfulLocalWrite(kind: LocalDataKind) {
        recordSuccessfulLocalWrite(record: .primary(for: kind))
    }

    func recordSuccessfulLocalWrite(record: LocalDataRecord) {
        if record == .draft && draftRecoveryUnreadable { return }
        if record == .queuedTurns && queueRecoveryUnreadable { return }
        if record == .pendingSend && pendingRecoveryUnreadable { return }
        if record == .activeRun && activeRecoveryUnreadable { return }
        if localRecordIssues[record] != nil { localRecordIssues.removeValue(forKey: record) }
        if record == .queuedTurns { queueSaveFailed = false }
    }

    /// A failed cold read is not an empty draft. No automatic write is
    /// allowed until the original record can be read or the user discards it.
    func restoreUnreadableDraft() -> LocalStoreWriteResult {
        guard draftRecoveryUnreadable, !runtimeRetired, let draftStore else { return .failed(.corruptFile) }
        let loaded = draftStore.loadDraftResult()
        guard loaded.result.succeeded else {
            recordLocalWrite(loaded.result, record: .draft)
            return loaded.result
        }
        // Keep the write guard set while publishing the recovered value.
        draft = loaded.value
        draftRecoveryUnreadable = false
        recordSuccessfulLocalWrite(record: .draft)
        return .ok
    }

    func abandonUnreadableDraft() -> LocalStoreWriteResult {
        guard draftRecoveryUnreadable, !runtimeRetired, let draftStore else { return .failed(.corruptFile) }
        let result = draftStore.save("")
        guard result.succeeded else {
            recordLocalWrite(result, record: .draft)
            return result
        }
        draft = ""
        draftRecoveryUnreadable = false
        recordSuccessfulLocalWrite(record: .draft)
        return .ok
    }

    /// Retry a pending legacy migration without changing the current in-memory
    /// draft or queue. A successful verified migration clears its category.
    @discardableResult
    func retryLocalMigration() -> LocalStoreWriteResult {
        guard !recoveryRecordsUnreadable else { return .failed(.corruptFile) }
        guard let draftStore else { return .ok }
        let results = draftStore.retryMigration()
        // Migration/read success does not prove the current in-memory value
        // was saved. Only a successful explicit write can clear a write issue.
        if !results.draft.succeeded { recordLocalWrite(results.draft, kind: .draft) }
        if !results.queue.succeeded { recordLocalWrite(results.queue, kind: .queue) }
        return results.draft.succeeded ? results.queue : results.draft
    }

    @discardableResult
    func validateLocalData() -> LocalStoreWriteResult {
        guard restoreUnreadableRecoveryRecords() else {
            return .failed(.corruptFile)
        }
        guard let draftStore else { return .ok }
        let migration = draftStore.retryMigration()
        let checks: [(LocalDataRecord, LocalStoreWriteResult)] = [
            (.draft, migration.draft), (.queuedTurns, migration.queue),
            (.pendingSend, draftStore.loadPending().result),
            (.activeRun, draftStore.loadActiveRun().result),
            (.attachmentDraft, draftStore.loadAttachmentDraft().result),
            (.runOutcome, draftStore.loadRunOutcome().result)
        ]
        for (record, result) in checks where !result.succeeded {
            recordLocalWrite(result, record: record)
        }
        let result = checks.first(where: { !$0.1.succeeded })?.1 ?? .ok
        // Reading old bytes (or a missing file) cannot acknowledge a failed
        // newer write. Preserve the warning until the corresponding write
        // succeeds; keep independent queue failures visible as well.
        return result
    }
}


@MainActor
final class ConversationRuntimeRegistry {
    struct Key: Hashable {
        let instanceID: String
        let accountScope: String
        let sessionID: String
    }
    private struct Entry {
        let model: NativeChatModel
        var presentation: UUID?
        var lastPresentation: UUID
        var access: UInt64
    }
    private var access: UInt64 = 0
    private var entries: [Key: Entry] = [:]

    func claim(_ key: Key, presentation: UUID, make: () -> NativeChatModel) -> NativeChatModel {
        access &+= 1
        if var entry = entries[key] {
            if entry.model.recoveryOnly {
                entry.model.recoveryOnly = false
                // Opening a recovery-only runtime is not permission to
                // automatically resume a queue restored from disk.
                entry.model.pauseQueueForRecovery()
            }
            entry.presentation = presentation
            entry.lastPresentation = presentation
            entry.access = access
            entries[key] = entry
            entry.model.setRecoveryPresentationVisible(true)
            return entry.model
        }
        let model = make()
        entries[key] = Entry(model: model, presentation: presentation,
            lastPresentation: presentation, access: access)
        return model
    }

    func restoreForRecovery(_ key: Key, make: () -> NativeChatModel) -> NativeChatModel? {
        guard entries[key] == nil else { return nil }
        access &+= 1
        let model = make()
        model.recoveryOnly = true
        model.setRecoveryPresentationVisible(false)
        model.pauseQueueForRecovery()
        entries[key] = Entry(model: model, presentation: nil,
            lastPresentation: UUID(), access: access)
        return model
    }

    func owns(_ key: Key, presentation: UUID) -> Bool {
        entries[key]?.presentation == presentation
    }

    func contains(_ key: Key) -> Bool { entries[key] != nil }
    func contains(_ key: Key, model: NativeChatModel) -> Bool { entries[key]?.model === model }
    func mayWriteDraft(_ key: Key, presentation: UUID) -> Bool {
        entries[key]?.lastPresentation == presentation
    }

    /// A sheet/scene may temporarily unmount the same view. Restore only its
    /// existing lease, never take ownership away from a newer presentation.
    func reattach(_ key: Key, presentation: UUID, model: NativeChatModel) -> Bool {
        guard var entry = entries[key], entry.model === model,
              entry.lastPresentation == presentation else { return false }
        entry.presentation = presentation
        entries[key] = entry
        model.setRecoveryPresentationVisible(true)
        return true
    }

    var all: [(Key, NativeChatModel)] {
        entries.map { ($0.key, $0.value.model) }
    }

    func detach(_ key: Key, presentation: UUID) {
        guard var entry = entries[key], entry.presentation == presentation else { return }
        entry.presentation = nil
        entries[key] = entry
        entry.model.setRecoveryPresentationVisible(false)
    }

    var detached: [(Key, NativeChatModel)] {
        entries.compactMap { key, entry in
            entry.presentation == nil ? (key, entry.model) : nil
        }
    }

    /// Keep the current route even if its presentation is temporarily hidden.
    /// Bound offscreen streaming memory; never evict an in-flight original POST
    /// or a runtime whose persistence is degraded. Remaining work has a durable
    /// receipt and is handed back to the app's read-only recovery coordinator.
    func pruneDetached(excluding current: Key?, limit: Int = 4,
                       onHandoff: (Key, NativeChatModel) -> Void = { _, _ in }) {
        let eligible = entries.filter { key, entry in
            key != current && entry.presentation == nil
        }
        for (key, entry) in eligible where !entry.model.hasUnsettledRuntime {
            retire(key)
        }
        let remaining = entries.filter { key, entry in
            key != current && entry.presentation == nil
        }
        let excess = max(0, remaining.count - limit)
        let evictable = remaining.filter { _, entry in
            let model = entry.model
            return !model.submitting && !model.sendingWhileRunning && !model.approving &&
                !model.clarifying && !model.stopping && model.localPersistenceIssue == nil &&
                !model.queuePersistenceFailed && !model.runRecoveryNoticeShown &&
                (model.activeTurnRecovery != nil || model.pendingSend != nil)
        }.sorted { $0.value.access < $1.value.access }
        for (key, entry) in evictable.prefix(excess) {
            onHandoff(key, entry.model)
            retire(key)
        }
    }

    func suspendAll() {
        for entry in entries.values { entry.model.disconnect() }
    }

    func retire(_ key: Key) {
        entries.removeValue(forKey: key)?.model.retireRuntime()
    }

    func retireScope(instanceID: String, accountScope: String? = nil) {
        let keys = entries.keys.filter { key in
            key.instanceID == instanceID &&
                (accountScope == nil || key.accountScope == accountScope)
        }
        for key in keys { retire(key) }
    }

    func detachScope(instanceID: String, accountScope: String) {
        for key in Array(entries.keys) where key.instanceID == instanceID && key.accountScope == accountScope {
            guard var entry = entries[key] else { continue }
            entry.presentation = nil
            entries[key] = entry
            entry.model.setRecoveryPresentationVisible(false)
        }
    }

    func retireAll() {
        let old = Array(entries.values)
        entries.removeAll()
        for entry in old { entry.model.retireRuntime() }
    }
}


/// Protected, bounded snapshot. Cursor, exact deduplication set and all
/// accumulator state are encoded in one atomic envelope, not separate files.
struct RunRecoveryCheckpoint: Codable, Sendable {
    let version: Int
    let scope: String
    let sessionID: String
    let receipt: ActiveTurnRecovery
    let historyEnd: Int?
    let olderOffset: Int
    let cursor: String
    let projection: ChatTranscript
    let approvals: [ChatPendingApproval]
    let clarifies: [ChatPendingClarify]

    func resumeProjection(scope: String, sessionID: String,
                          receipt: ActiveTurnRecovery, snapshot: ChatSnapshot) -> ChatTranscript? {
        guard version == 1, self.scope == scope, self.sessionID == sessionID,
              self.receipt == receipt, receipt.terminalStatus == nil,
              snapshot.sessionID == sessionID, !snapshot.readOnly,
              snapshot.activeRunEvidence == .active(receipt.runID),
              projection.canResume(at: cursor), olderOffset >= 0 else { return nil }
        // The checkpoint owns a local stream, not a canonical history proof.
        // Without a boundary, retain it only when the server's known base is
        // unchanged; never infer a message association by repeated text.
        guard let historyEnd else {
            let base = projection.messages.filter { $0.sourceIndex != nil }
            guard snapshot.messages == base else { return nil }
            let toolsByID = Dictionary(projection.tools.map { ($0.id, $0) },
                                       uniquingKeysWith: { first, _ in first })
            guard snapshot.tools.allSatisfy({ toolsByID[$0.id] == $0 }) else { return nil }
            return projection
        }
        guard historyEnd >= 0, historyEnd < Int.max,
              snapshot.rawMessageEndIndex >= historyEnd,
              snapshot.rawMessageEndIndex <= historyEnd + 1 else { return nil }
        var result = projection
        var messageIndexByID = Dictionary(
            result.messages.enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { first, _ in first })
        // A newer canonical assistant or tool window is incompatible with this
        // projection; rebuild from server history instead of risking duplicates.
        for row in snapshot.messages {
            if let index = messageIndexByID[row.id] {
                let existing = result.messages[index]
                guard existing.role == row.role, existing.content == row.content,
                      existing.sourceIndex == row.sourceIndex,
                      existing.attachmentPaths == row.attachmentPaths else { return nil }
            } else {
                // The original accepted local bubble may acquire its canonical
                // server ID after the last checkpoint. Only that exact row is
                // allowed; another user/assistant means the base changed.
                guard row.sourceIndex == historyEnd, row.role == "user",
                      row.content == receipt.text, Set(row.attachmentPaths) == receipt.attachmentPaths,
                      let index = result.messages.lastIndex(where: {
                        $0.role == "user" && $0.sourceIndex == nil && $0.delivery == .accepted &&
                        $0.content == receipt.text && Set($0.attachmentPaths) == receipt.attachmentPaths
                      }) else { return nil }
                let previousID = result.messages[index].id
                result.messages[index] = row
                messageIndexByID.removeValue(forKey: previousID)
                messageIndexByID[row.id] = index
                for toolIndex in result.tools.indices where result.tools[toolIndex].afterMessageID == previousID {
                    result.tools[toolIndex].afterMessageID = row.id
                }
            }
        }
        let toolsByID = Dictionary(result.tools.map { ($0.id, $0) },
                                   uniquingKeysWith: { first, _ in first })
        for tool in snapshot.tools {
            guard let existing = toolsByID[tool.id],
                  existing.done == tool.done, existing.isError == tool.isError,
                  existing.result == tool.result, existing.args == tool.args else { return nil }
        }
        return result
    }
}


/// Displayable result survives receipt retirement. It is never a source of
/// sending authority; current server history and active receipts decide that.
struct RunFinalizedRecord: Codable, Equatable {
    let scope: String
    let sessionID: String
    let runID: String
    let outcome: RunTerminalStatus
    let historyEnd: Int
    let headID: String?
}
