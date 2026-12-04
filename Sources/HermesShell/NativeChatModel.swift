#if canImport(SwiftUI)
import SwiftUI
import Combine
#else
import Foundation
#endif

enum AttachmentResetPolicy {
    static func shouldReset(accepted: Bool, hasError: Bool, uncertain: Bool) -> Bool {
        accepted && !hasError && !uncertain
    }
}

enum ChatSendMode: String, CaseIterable, Identifiable {
    case steer
    case queue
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

    var hint: String {
        switch self {
        case .steer: return "当前回复继续跑，你的话在下一个工具结果处插进去"
        case .queue: return "等这轮回复结束再自动发出去"
        case .interrupt: return "立刻停掉这轮回复，然后发送"
        }
    }
}


struct ChatPendingApproval: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let runID: String
    let requestID: String?
    let executionGeneration: Int
    let detail: String
    let command: String?
    let choices: [String]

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
    typealias PendingSend = OutboxPendingSend

    @Published var transcript = ChatTranscript()

    @Published var streamActivity: GatewayStreamActivity = .detached
    @Published var authenticationRequired = false

    @Published var completedReplies: UInt = 0
    @Published var runRecoveryNoticeShown = false
    @Published var readOnly = false
    @Published var observedRun: GatewayRunObservation = .none
    var awaitingObservedSuccessorOf: String?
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
    @Published var suspended = false
    @Published var reconciling = false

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
    var dispatchIdle: Bool {
        !running && !syncing && !authenticationRequired
    }

    func noteRunRecoveryState() {
        guard api.runRecoveryUnavailable else { return }
        guard !runRecoveryNoticeShown else { return }
        runRecoveryNoticeShown = true
        recordRuntimeLog(.warning, "recovery",
            "run record persistence unavailable; relaunch recovery degraded")
    }

    @Published var olderOffset = 0
    @Published var olderLimitReached = false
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
    var pendingSlashCommand: ChatSlashCommand.Match?
    @Published var pendingAbsent = false
    @Published var incompletePendingControlsRunID: String?
    @Published var pendingApprovals: [ChatPendingApproval] = []
    var pendingApproval: ChatPendingApproval? { pendingApprovals.last }
    var onApprovalArrived: ((_ sessionID: String, _ requestID: String?) -> Void)?
    var onApprovalResolved: ((_ sessionID: String, _ requestID: String?) -> Void)?
    @Published var approving = false
    var approvalSubmission = UUID()
    @Published var pendingClarifies: [ChatPendingClarify] = []
    var pendingClarify: ChatPendingClarify? { pendingClarifies.last }
    var onClarifyArrived: ((_ sessionID: String, _ requestID: String?) -> Void)?
    var onClarifyResolved: ((_ sessionID: String, _ requestID: String?) -> Void)?
    @Published var clarifying = false
    var clarifySubmission = UUID()
    var stopSubmission = UUID()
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
            if !result.succeeded { recordLocalWrite(result, kind: .draft) }
        }
    }
    func clearOriginalDraft(_ original: String) {
        guard !runtimeRetired, draft == original else { return }
        if let store = draftStore {
            let current = store.loadDraftResult()
            guard current.result.succeeded, current.value == original else { return }
        }
        draft = ""
    }

    @Published var streamID: String?
    @Published var sessionModel: String?
    @Published var sessionProvider: String?
    @Published private(set) var requestedReasoningEffort: String?
    private var reasoningPreferenceKey: String {
        ReasoningEffortPolicy.preferenceKey(scope: displayScope, sessionID: sessionID)
    }
    func chooseReasoningEffort(_ effort: String?) {
        guard api.supportsReasoningEffort, ReasoningEffortPolicy.allowed(effort) else { return }
        requestedReasoningEffort = effort
        if let effort { UserDefaults.standard.set(effort, forKey: reasoningPreferenceKey) }
        else { UserDefaults.standard.removeObject(forKey: reasoningPreferenceKey) }
    }
    @Published var reasoning: String = ""
    let sessionID: String
    let api:NativeChatService
    private(set) var runtimeRetired = false
    var recoveryOnly = false
    var serverQueueDeliveryID: String?
    @Published var serverFIFOAdmissionVerified = false
    var serverFIFOAuthorityTask: Task<Void, Never>?
    var capacityRetryTask: Task<Void, Never>?
    var capacityRetryTicket: UUID?
    var capacityRetryAttempt = 0
    @Published var attachmentPreparationID: String?
    let outboxAttachmentDelivery = MessageOutbox.AttachmentDelivery()
    @Published var settledLocalAttachmentIDs: [UUID] = []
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

    func cancelCheckpointEncoding() {
        checkpointEncodingTicket = nil
        checkpointEncodingTask?.cancel()
        checkpointEncodingTask = nil
    }

    func persistRecoveryCheckpoint(force: Bool = false) {
        if force { cancelCheckpointEncoding() }
        guard !runtimeRetired, checkpointEncodingTask == nil,
              let store = draftStore, let receipt = activeTurnRecovery,
              receipt.terminalStatus == nil, pendingSend == nil,
              streamID == receipt.runID, let cursor = lastEventID else { return }
        let historyEnd = confirmedHistoryEnd
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastCheckpointWrite >= 2 else { return }
        guard buffer.canPersistCheckpoint(
            at: cursor, maxBytes: LocalDataFileStore.maxCheckpointBytes) else { return }
        lastCheckpointWrite = now
        let checkpoint = RunRecoveryCheckpoint(version: 1, scope: displayScope,
            sessionID: sessionID, receipt: receipt, historyEnd: historyEnd,
            olderOffset: olderOffset, cursor: cursor, projection: buffer,
            approvals: pendingApprovals, clarifies: pendingClarifies)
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
            _ = store.saveCheckpoint(encoded)
        }
    }

    func restoreRecoveryCheckpoint(from snapshot: ChatSnapshot) {
        guard !recoveryCheckpointRead, snapshot.activeRunEvidence != .unknown else { return }
        recoveryCheckpointRead = true
        guard lastEventID == nil, let store = draftStore, let receipt = activeTurnRecovery,
              receipt.terminalStatus == nil, pendingSend == nil,
              let data = store.loadCheckpoint().value,
              let saved = try? JSONDecoder().decode(RunRecoveryCheckpoint.self, from: data),
              let projection = saved.resumeProjection(scope: displayScope, sessionID: sessionID,
                  receipt: receipt, snapshot: snapshot) else { return }
        buffer = projection
        lastEventID = saved.cursor
        olderOffset = saved.olderOffset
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
        capacityRetryTask?.cancel()
        capacityRetryTask = nil
        capacityRetryTicket = nil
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
    var activeTurnHistoryBoundary: Int? { activeTurnRecovery?.historyEnd }
    private(set) var activeTurnRecovery: ActiveTurnRecovery? {
        get { messageOutbox.acceptedReceipt }
        set { messageOutbox.restoreAccepted(newValue) }
    }
    var archivedRunReplies: [RunReplyArchive] { conversationStore.archives }
    var archiveBackfillTask: Task<Void, Never>?
    var archiveBackfillTicket: UUID?
    var historyContentReadGeneration: UInt?
    var latestSubmissionFocus: ChatTurnFocusProof?
    var latestRecoverySnapshot: ChatSnapshot?
    var acceptedHistoryWalk: RecoveryHistoryWalk?
    var pendingHistoryWalk: RecoveryHistoryWalk?
    var recoveryPagesPerPass = 63
    @Published var unavailableRunStatusID: String?
    @Published var activeRecoveryUnreadable = false
    var authenticationReported = false
    var streamTask: Task<Void,Never>?
    var activeRunProbeTask: Task<Void,Never>?
    var activeRunProbeRunID: String?
    var activeRunProbeTicket: UUID?
    var automaticReconciliationTask: Task<Void, Never>?
    var automaticReconciliationTicket: UUID?
    var automaticReconciliationWaiting = false
    @Published var automaticRecoveryQuiet = false
    var automaticReconciliationSteadyNanoseconds: UInt64 = 3_000_000_000
    var automaticReconciliationOffscreenNanoseconds: UInt64 = 10_000_000_000
    var automaticReconciliationUnavailableNanoseconds: UInt64 = 20_000_000_000
    var exhaustedUnavailableRunID: String?
    let automaticUnavailableProbeLimit = 6
    var automaticDeepRecoveryRetryNanoseconds: UInt64 = 30_000_000_000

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
    var historyLoadFailurePending = false
    var stopStatusPollTask: Task<Void, Never>?
    var stopStatusPollTicket: UUID?
    var stopStatusProbeInFlight = false
    var stopStatusProbeFailures = 0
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
    var lastEventID: String? {
        get { buffer.lastEventID }
        set { buffer.lastEventID = newValue }
    }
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
    @Published var sendMode: ChatSendMode = .queue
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

    @discardableResult
    func reconcileOutboxAttachmentStages(sessionID: String,
                                         to store: ChatDraftStore) -> LocalStoreWriteResult {
        guard store.supportsProtectedOutboxAttachments else { return .ok }
        return messageOutbox.reconcileAttachmentStages(sessionID: sessionID, to: store)
    }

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

    var queueEditingTurnID: String? {
        get { messageOutbox.editingTurnID }
        set { messageOutbox.editingTurnID = newValue }
    }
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
    var queuedText: String? { queuedTurns.first?.summary }
    var queueSaveFailed: Bool {
        get { messageOutbox.saveFailed }
        set { messageOutbox.saveFailed = newValue }
    }
    var queueClearRefusal: String? {
        get { messageOutbox.clearRefusal }
        set { messageOutbox.clearRefusal = newValue }
    }
    @Published private(set) var localRecordIssues: [LocalDataRecord: LocalDataIssue] = [:]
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
    var queuePersistenceFailed: Bool {
        queueRecoveryUnreadable || queueSaveFailed || localPersistenceIssues[.queue] != nil
    }
    @Published var sendingWhileRunning = false
    static let cachedWarmupMessages = 60
    static let maxLoadedMessages = 2000
    static let maxLoadedBytes = 16 * 1024 * 1024
    static let attachmentOnlyText = ChatAttachmentPlaceholder.systemText
    @Published var pendingRecoveryUnreadable = false
    @Published private(set) var queueRecoveryUnreadable = false
    var recoveryRecordsUnreadable: Bool {
        pendingRecoveryUnreadable || activeRecoveryUnreadable || queueRecoveryUnreadable
    }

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

    func reconcileAttachmentStagesIfRecoveryReadable() {
        guard !recoveryRecordsUnreadable, let store = draftStore else { return }
        _ = reconcileOutboxAttachmentStages(sessionID: sessionID, to: store)
    }

    private func restoreQueueSnapshot(_ turns: [ChatQueuedTurn]) {
        messageOutbox.restore(turns)
        if messageOutbox.requiresRecoveryPauseAfterRestore {
            pauseQueueForRecovery()
        }
    }

    private func restoreDurableOutboxRecoveryPause() {
        guard pendingSend != nil || recoveryRecordsUnreadable else { return }
        pauseQueueForRecovery()
    }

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

    @discardableResult
    func preparePendingSubmission(_ pending: PendingSend) -> LocalStoreWriteResult {
        guard !runtimeRetired, !pendingRecoveryUnreadable else {
            return .failed(pendingRecoveryUnreadable ? .corruptFile : .diskWrite)
        }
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

    @discardableResult
    func rememberAcceptedTurn(runID: String, text: String,
                              attachments: [ChatAttachmentPayload],
                              knownIDs: Set<String>,
                              pendingSend: PendingSend,
                              command: ChatSlashCommand.Match?) -> Bool {
        guard !runtimeRetired else { return false }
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
        if localRecordIssues[.runArchive] != nil &&
            conversationStore.archivesAreReadable(from: store, scope: displayScope, sessionID: sessionID) {
            recordSuccessfulLocalWrite(record: .runArchive)
        }
        return true
    }

    func retireSynchronizedArchives(in snapshot: ChatSnapshot) {
        guard snapshot.sessionID == sessionID, !runtimeRetired, let store = draftStore,
              !archivedRunReplies.isEmpty else { return }
        let result = conversationStore.retireRepresentedArchives(in: snapshot,
            excludingRunID: activeTurnRecovery?.runID, from: store)
        if !result.succeeded { recordLocalWrite(result, record: .runArchive) }
    }

    @discardableResult
    func clearAcceptedTurnRecovery() -> Bool {
        guard !runtimeRetired else { return false }
        guard let receipt = activeTurnRecovery else { return true }
        guard settleAcceptedReceipt(receipt) else {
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
            observedRun = .none
            submissionDisposition = OutboxDeliveryDisposition.none
            historyFresh = !recoveryRecordsUnreadable
            error = nil
            notice = "已按你的确认恢复原会话。原消息未重发，队列保持暂停。"
            return !uncertain
        } catch {
            if revision == generation && !runtimeRetired && !suspended {
                if !handleAuthenticationFailure(error) {
                    historyFresh = false
                }
            }
            return false
        }
    }

    func confirmEndedRunLocally() async -> Bool {
        guard canConfirmEndedRunLocally,
              let runID = activeTurnRecovery?.runID ?? unavailableRunStatusID else { return false }
        let receipt = activeTurnRecovery
        guard let generation = beginExplicitRecovery() else { return false }
        defer { finishExplicitRecovery(generation: generation) }
        do {
            if api.separatesRunAndHistory, let receipt, draftStore != nil {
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
            let streamed = buffer.messages.filter { $0.role == "assistant" && $0.id.hasPrefix("streaming:") }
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
            streamID = nil
            lastEventID = nil
            buffer.terminal = false
            try applySnapshot(fresh, preserveLoadedOlder: true)
            acceptedHistoryWalk = nil
            pendingHistoryWalk = nil
            reapedTransportRunID = nil
            unavailableRunStatusID = nil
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
        observedRun.observe(.unknown(runID: activeTurnRecovery?.runID))
        notice = "已放弃损坏的任务记录，请同步消息；不会自动重发或继续队列。"
    }


    struct PlaceholderCandidate {
        let localID: String
        let historyEnd: Int?
        let knownIDs: Set<String>
        let text: String
        let attachmentPaths: Set<String>
    }
    var placeholderCandidates: [PlaceholderCandidate] = []

    private var networkMutationSafe: Bool {
        let mayDeferOlderRun = canDeferOlderRunToServerFIFO
        return !readOnly && !runtimeRetired && !suspended && !authenticationRequired &&
            conversationStore.executionAuthorityVerified &&
            !messageOutbox.blocksLocalNetworkMutation &&
            !recoveryRecordsUnreadable &&
            (mayDeferOlderRun || !messageOutbox.hasUnresolvedDelivery) &&
            (mayDeferOlderRun || !observedRun.isUnknown) &&
            (mayDeferOlderRun ||
                !queuedTurns.contains(where: { $0.needsReconcile && $0.submissionKey != nil })) &&
            (mayDeferOlderRun || activeTurnRecovery == nil || running)
    }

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

    func setConfirmedModel(_ model: String, provider: String?) {
        if sessionModel != model || sessionProvider != provider {
            chooseReasoningEffort(nil)
        }
        sessionModel = model
        sessionProvider = provider
    }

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
        let recovery = hidesRoutineRecoveryNotice
        return SessionPresentationState(activity: currentActivity,
            transcriptAvailable: !transcript.messages.isEmpty,
            routineRecovery: recovery, requiresAction: requiresAction,
            verificationPending: verification, errorPresent: error != nil,
            warningPresent: error != nil || verification || persistence,
            notice: notice, noticeText: presentationNoticeText, reasoning: reasoning)
    }

    private var presentationNoticeText: String {
        if queuePersistenceFailed, localPersistenceIssue == nil {
            return "消息队列未能可靠保存；当前内容仍在内存中。点详情查看处理方式。"
        }
        if let issue = localPersistenceIssue {
            let name: String
            switch issue.kind {
            case .draft: name = "草稿"
            case .queue: name = "消息队列"
            case .historyCache: name = "历史缓存"
            case .runRecovery: name = "任务恢复信息"
            }
            return "\(name)未能可靠保存；当前内容仍在内存中。点详情查看处理方式。"
        }
        if outboxStorageNeedsAttention {
            return outboxStorageIssueText + " 点详情查看处理方式。"
        }
        if runRecoveryNoticeShown,
           error == nil, cachedHistoryDate == nil,
           !hasPendingSend, !uncertain {
            return "这次回复的恢复信息未能完整保存；不会重复发送，重启 App 后可能需要重新同步。"
        }
        if authenticationRequired { return activity.title }
        if cachedHistoryDate != nil, error != nil {
            return "同步失败 · 已显示本地历史"
        }
        if hasPendingSend { return notice ?? "暂未确认送达 · 已保留文字和附件" }
        if uncertain { return notice ?? "回复状态尚未确认，不会重复发送" }
        return error ?? activity.title
    }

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

    let displayScope: String

    init(sessionID:String,api:NativeChatService,draftStore:ChatDraftStore? = nil,
         historyStore:ChatHistoryStore? = nil, displayScope:String = "") {
        self.sessionID = sessionID
        self.api = api
        self.draftStore = draftStore
        self.historyStore = historyStore
        self.displayScope = displayScope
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
                submissionDisposition = .awaitingDecision
                pendingRecoveryUnreadable = true
                localRecordIssues[.pendingSend] = LocalDataIssue(kind: .queue, failure: .corruptFile, observedAt: Date())
            }
        } else if let failure = restored?.result.failure {
            pendingRecoveryUnreadable = true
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
                observedRun.observe(.unknown(runID: activeTurnRecovery?.runID))
                localRecordIssues[.activeRun] = LocalDataIssue(
                    kind: .runRecovery, failure: .corruptFile, observedAt: Date())
            }
        } else if let failure = initialActiveRun?.result.failure {
            activeRecoveryUnreadable = true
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

    func recordVerifiedLocalRetry(_ result: LocalStoreWriteResult, kind: LocalDataKind) {
        if result.succeeded {
            recordSuccessfulLocalWrite(kind: kind)
        } else {
            recordLocalWrite(result, kind: kind)
        }
    }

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

    func restoreUnreadableDraft() -> LocalStoreWriteResult {
        guard draftRecoveryUnreadable, !runtimeRetired, let draftStore else { return .failed(.corruptFile) }
        let loaded = draftStore.loadDraftResult()
        guard loaded.result.succeeded else {
            recordLocalWrite(loaded.result, record: .draft)
            return loaded.result
        }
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

    @discardableResult
    func retryLocalMigration() -> LocalStoreWriteResult {
        guard !recoveryRecordsUnreadable else { return .failed(.corruptFile) }
        guard let draftStore else { return .ok }
        let results = draftStore.retryMigration()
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
        for row in snapshot.messages {
            if let index = messageIndexByID[row.id] {
                let existing = result.messages[index]
                guard existing.role == row.role, existing.content == row.content,
                      existing.sourceIndex == row.sourceIndex,
                      existing.attachmentPaths == row.attachmentPaths else { return nil }
            } else {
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

struct RunFinalizedRecord: Codable, Equatable {
    let scope: String
    let sessionID: String
    let runID: String
    let outcome: RunTerminalStatus
    let historyEnd: Int
    let headID: String?
}
