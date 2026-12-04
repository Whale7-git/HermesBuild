import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif

struct ArchiveUndoTarget: Identifiable, Equatable {
    let sessionID: String
    let title: String
    var id: String { sessionID }
}

struct BatchActionResult: Equatable {
    let succeeded: Int
    let failed: Int
    var isFullSuccess: Bool { failed == 0 }
}

struct SessionRefreshPolicy: Equatable {
    let totalTimeout: TimeInterval

    static let standard = SessionRefreshPolicy(totalTimeout: 45)
}

struct ForegroundListRefreshPolicy {
    static let freshnessWindow: TimeInterval = 12
    static let attemptCooldown: TimeInterval = 12

    private(set) var attemptScope: String?
    private(set) var attemptedAt: Date?

    mutating func shouldRefresh(wasActive: Bool, isActive: Bool, scope: String,
                                lastSuccess: Date?, now: Date = Date()) -> Bool {
        guard !wasActive, isActive, !scope.isEmpty else { return false }
        if attemptScope == scope, let attemptedAt {
            let age = now.timeIntervalSince(attemptedAt)
            if age >= 0 && age < Self.attemptCooldown { return false }
        }
        if let lastSuccess {
            let age = now.timeIntervalSince(lastSuccess)
            if age >= 0 && age < Self.freshnessWindow { return false }
        }
        attemptScope = scope
        attemptedAt = now
        return true
    }
}

struct SessionRefreshTimeout: Error {}

@MainActor
enum SessionRefreshLoader {
    static func load(api: GatewayBackend, policy: SessionRefreshPolicy) async throws -> [SessionSummary] {
        let timeoutNanoseconds = UInt64(max(0.001, policy.totalTimeout) * 1_000_000_000)
        return try await withThrowingTaskGroup(of: [SessionSummary].self) { group in
            group.addTask { @MainActor in
                return try await api.sessions()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                throw SessionRefreshTimeout()
            }
            defer { group.cancelAll() }
            guard let rows = try await group.next() else { throw URLError(.badServerResponse) }
            return rows
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published var instances: [HermesInstance]
    @Published var activeIndex: Int
    @Published var sessions: [SessionSummary] = [] {
        didSet { taskDerivedDirty = true; visibleTasksDirty = true }
    }
    @Published var loadingSessions = false
    @Published private(set) var hasLoadedSessions = false
    private var sessionListCache: [String: [SessionSummary]] = [:]
    private var sessionListCacheOrder: [String] = []
    private let sessionListCacheLimit = 8

    private var sessionListScopeKey: String {
        historyInstanceID + "|" + historyAccountScope
    }

    private func rememberSessionList(_ rows: [SessionSummary], scope: String) {
        sessionListCache[scope] = rows
        sessionListCacheOrder.removeAll { $0 == scope }
        sessionListCacheOrder.append(scope)
        while sessionListCacheOrder.count > sessionListCacheLimit {
            let removed = sessionListCacheOrder.removeFirst()
            sessionListCache.removeValue(forKey: removed)
        }
    }

    private func forgetSessionList(scope: String) {
        sessionListCache.removeValue(forKey: scope)
        sessionListCacheOrder.removeAll { $0 == scope }
    }
    @Published var errorText: String?
    @Published private(set) var localCleanupWarning: String?
    @Published private(set) var sessionTaskPersistenceWarning: String?

    private func recordCleanupResult(_ result: LocalStoreWriteResult) {
        guard !result.succeeded else { return }
        localCleanupWarning = "部分本地草稿或发送记录清理失败，数据可能仍留在设备上。"
        RuntimeLogRecorder.shared.recordApp(.error, "local-cleanup",
            "protected file cleanup failed")
    }

    private func recordHistoryCleanupResult(_ report: ChatHistoryStore.CleanupReport) {
        guard !report.succeeded else { return }
        localCleanupWarning = "本地历史缓存清理未完成（\(report.failed) 项失败或无法确认），部分文件可能仍在设备上。"
        RuntimeLogRecorder.shared.recordApp(.error, "history-cleanup",
            "history cache cleanup incomplete failures=\(report.failed)")
    }

    @discardableResult
    private func persistSessionTaskObservations(
        _ values: [String: SessionTaskObservation],
        instanceID: String,
        accountScope: String
    ) -> Bool {
        guard !damagedTaskStore else {
            sessionTaskPersistenceWarning =
                "任务状态存储损坏，已保留原始记录；请在侧栏明确清除损坏数据后重新同步。"
            return false
        }
        let saved = SessionTaskStore.save(
            values, instanceID: instanceID, accountScope: accountScope)
        if saved {
            sessionTaskPersistenceWarning = nil
            return true
        }
        sessionTaskPersistenceWarning =
            "任务状态暂时无法保存到设备；本次使用不受影响，重启后可能需要重新同步。"
        RuntimeLogRecorder.shared.recordApp(.error, "task-store",
            "task observation persistence failed")
        return false
    }

    @Published private(set) var lastSessionRefresh: Date?
    @Published private(set) var credentialWarning: String?
    @Published var needsLogin = false
    @Published var creating = false
    @Published var currentSessionID: String?
    @Published private(set) var appIsActive = false
    @Published private(set) var conversationIsVisible = false
    @Published var showSettings = false
    @Published var modelCatalog: ModelCatalog?
    @Published var catalogLoading = false
    @Published var sessionActionBusy = false
    @Published var sessionActionError: String?
    @Published private(set) var lastArchiveUndo: [ArchiveUndoTarget] = []
    @Published private(set) var completedSessionIDs: Set<String> = []
    @Published private(set) var sessionTaskObservations: [String: SessionTaskObservation] = [:] {
        didSet { taskDerivedDirty = true; visibleTasksDirty = true }
    }
    private var taskDerivedDirty = true
    private var visibleTasksDirty = true
    private var visibleTasks: [SessionTaskSummary] = []
    private var visibleByID: [String: SessionTaskSummary] = [:]
    private var visibleHomeAll = SessionHomeSections(sessions: [])
    private var visibleHomePinned = SessionHomeSections(sessions: [])
    private var visibleRevision: UInt64 = 0
    private var damagedTaskStore = false
    private var taskDerivedState = SessionTaskDerivedState()
    private var dormantAdmission = DormantRuntimeAdmission()
    #if canImport(UIKit)
    let conversationRuntimes = ConversationRuntimeRegistry()

    private func ownsRuntime(instanceID: String, accountScope: String, sessionID: String) -> Bool {
        conversationRuntimes.contains(.init(instanceID: instanceID,
            accountScope: accountScope, sessionID: sessionID))
    }

    func recordRuntimeSignals(_ model: NativeChatModel, key: ConversationRuntimeRegistry.Key,
                              handoff: Bool = false) {
        guard !model.runtimeRetired,
              conversationRuntimes.contains(key, model: model),
              ChatHistoryIdentity.accountScope(instanceID: key.instanceID) == key.accountScope,
              instances.contains(where: {
                  ChatHistoryIdentity.instanceID(id: $0.id, baseURL: $0.baseURL) == key.instanceID
              }) else { return }
        var signals: Set<SessionTaskSignal> = []
        if model.running { signals.insert(.running) }
        if !model.pendingApprovals.isEmpty { signals.insert(.waitingForApproval) }
        if !model.pendingClarifies.isEmpty { signals.insert(.waitingForClarify) }
        if model.stopping { signals.insert(.stopping) }
        let presentation = model.presentationState
        if presentation.needsVerification || model.activeRecoveryUnreadable {
            signals.insert(.needsVerification)
        } else if presentation.showsProgress && !model.running && !model.submitting {
            signals.insert(.synchronizing)
        }
        if handoff && (model.activeTurnRecovery != nil || model.hasPendingSend) {
            signals.insert(.recoveryTracked)
        }
        if !model.running && !model.submitting && !model.hasPendingSend &&
            model.activeTurnRecovery == nil {
            switch model.lastFinalizedOutcome {
            case .failed?: signals.insert(.terminalFailed)
            case .cancelled?: signals.insert(.terminalCancelled)
            case .interrupted?: signals.insert(.terminalInterrupted)
            default: break
            }
        }
        if model.runRecoveryNoticeShown || model.localPersistenceIssue != nil ||
            model.queuePersistenceFailed || model.outboxStorageNeedsAttention {
            signals.insert(.recoveryIssue)
        }
        if model.activeTurnRecovery != nil || model.hasPendingSend {
            signals.insert(.recoveryTracked)
        }
        if historyInstanceID == key.instanceID && historyAccountScope == key.accountScope {
            setSessionTaskSignals(signals, for: key.sessionID)
        } else {
            var rows: [String: SessionTaskObservation]
            switch SessionTaskStore.inspect(instanceID: key.instanceID, accountScope: key.accountScope) {
            case .missing: rows = [:]
            case .loaded(let existing): rows = existing
            case .corrupt: return
            }
            let persisted = SessionTaskCenter.persistable(signals)
            guard persisted != (rows[key.sessionID]?.signals ?? []) else { return }
            if persisted.isEmpty { rows.removeValue(forKey: key.sessionID) }
            else { rows[key.sessionID] = SessionTaskObservation.updating(rows[key.sessionID], signals: persisted) }
            if !SessionTaskStore.save(rows, instanceID: key.instanceID, accountScope: key.accountScope) {
                sessionTaskPersistenceWarning = "部分任务状态未能保存到设备。"
            }
        }
    }

    func bindRuntime(_ model: NativeChatModel, key: ConversationRuntimeRegistry.Key) {
        model.recoveryInstanceID = key.instanceID
        model.observeRuntime { [weak self, weak model] in
            guard let self, let model, self.conversationRuntimes.contains(key, model: model) else { return }
            self.recordRuntimeSignals(model, key: key)
            if self.appIsActive { model.scheduleAutomaticReconciliation() }
        }
    }

    private func restoreDormantRuntime(_ candidate: DormantRuntimeAdmission.Candidate) -> Bool {
        let key = ConversationRuntimeRegistry.Key(instanceID: candidate.key.instanceID,
            accountScope: candidate.key.accountScope, sessionID: candidate.key.sessionID)
        guard appIsActive, !clearingHistory,
              !(historyInstanceID == key.instanceID && historyAccountScope == key.accountScope &&
                currentSessionID == key.sessionID),
              ChatHistoryIdentity.accountScope(instanceID: key.instanceID) == key.accountScope else { return false }
        if conversationRuntimes.detached.count >= 4 {
            let current = currentSessionID.map { ConversationRuntimeRegistry.Key(
                instanceID: historyInstanceID, accountScope: historyAccountScope, sessionID: $0) }
            conversationRuntimes.pruneDetached(excluding: current, limit: 3) { [weak self] oldKey, oldModel in
                self?.recordRuntimeSignals(oldModel, key: oldKey, handoff: true)
            }
        }
        guard conversationRuntimes.detached.count < 4 else { return false }
        guard let model = conversationRuntimes.restoreForRecovery(key, make: {
            let files = LocalDataFileStore(instanceID: key.instanceID,
                accountScope: key.accountScope, sessionID: key.sessionID)
            let store = ChatDraftStore(instanceID: key.instanceID, accountScope: key.accountScope,
                sessionID: key.sessionID, fileStore: files)
            let history = ChatHistoryStore(instanceID: key.instanceID,
                sessionID: key.sessionID, accountScope: key.accountScope)
            return NativeChatModel(sessionID: key.sessionID, api: candidate.api,
                draftStore: store, historyStore: history,
                displayScope: key.instanceID + "|" + key.accountScope)
        }) else { return false }
        bindRuntime(model, key: key)
        Task { @MainActor [weak self, weak model] in
            guard let self, let model, self.appIsActive, !model.runtimeRetired,
                  self.conversationRuntimes.contains(key, model: model) else { return }
            await model.load(silent: true)
            model.scheduleAutomaticReconciliation(immediate: true)
        }
        return true
    }

    private func wakeDetachedRuntimes() {
        for (key, model) in conversationRuntimes.detached {
            recordRuntimeSignals(model, key: key)
            guard appIsActive else { continue }
            if model.suspended && !model.submitting {
                Task { [weak self, weak model] in
                    guard let self, let model, self.appIsActive,
                          self.conversationRuntimes.contains(key, model: model),
                          !model.runtimeRetired, model.suspended else { return }
                    await model.resumeForeground()
                    model.scheduleAutomaticReconciliation()
                }
            } else {
                model.scheduleAutomaticReconciliation()
            }
        }
        let current = currentSessionID.map { ConversationRuntimeRegistry.Key(
            instanceID: historyInstanceID, accountScope: historyAccountScope, sessionID: $0) }
        conversationRuntimes.pruneDetached(excluding: current) { [weak self] key, model in
            self?.recordRuntimeSignals(model, key: key, handoff: true)
        }
        if appIsActive {
            for (_, model) in conversationRuntimes.all where model.stopping && !model.suspended {
                model.scheduleStopStatusPolling()
            }
        }
    }
    #else
    private func ownsRuntime(instanceID: String, accountScope: String, sessionID: String) -> Bool { false }
    #endif
    let notifier: any TaskNotificationDelivering
    private var pendingRequestNotificationIDs: [String: Set<String>] = [:]
    private var requestTaskSignals: Set<SessionRequestSignalLedger.Key> = []
    @Published private(set) var taskAcknowledgements: [TaskAcknowledgement] = [] {
        didSet { visibleTasksDirty = true }
    }
    @Published private(set) var taskAcknowledgementWarning: String?
    private var taskAckDirty = true
    private var taskAckLoaded = false
    var pendingFork: (sessionID: String, plan: MessageForkPlan)?
    private var homeTurnClaim = HomeTurnClaim()
    private(set) var homeAttachmentIntent: HomeAttachmentIntent?
    var homeAttachmentSessionID: String? { homeAttachmentIntent?.sessionID }
    @Published private(set) var homeSendError: String?

    func forkMessage(_ plan: MessageForkPlan, from sessionID: String) async {
        guard !sessionActionBusy else { return }
        lastArchiveUndo = []
        let scope = actionScope
        let requestAPI = api
        sessionActionBusy = true
        sessionActionError = nil
        defer { if isCurrent(scope) { sessionActionBusy = false } }
        do {
            let boundary = try await requestAPI.history(sessionID: sessionID, before: plan.keepCount + 1)
            guard isCurrent(scope) else { return }
            guard boundary.messages.contains(where: { $0.id == plan.sourceMessageID && $0.content == plan.text && $0.sourceIndex == plan.keepCount && $0.attachmentPaths == plan.attachmentPaths }) else {
                throw ChatCoreError.server("原会话内容已变化，请刷新后重新操作。")
            }
            guard isCurrent(scope), currentSessionID == sessionID else { return }
            let newID = try await requestAPI.forkSession(sessionID: sessionID, keepCount: plan.keepCount)
            guard isCurrent(scope), currentSessionID == sessionID else { return }
            pendingFork = (newID, plan)
            currentSessionID = newID
        } catch {
            guard isCurrent(scope), currentSessionID == sessionID else { return }
            sessionActionError = HermesErrorPresentation.userMessage(for: error)
        }
    }

    func consumeFork(for sessionID: String) -> MessageForkPlan? {
        guard let pendingFork, pendingFork.sessionID == sessionID else { return nil }
        self.pendingFork = nil
        return pendingFork.plan
    }
    private struct ActionScope: Equatable {
        let instanceID: UUID
        let accountScope: String
        let token: Int
    }

    private var actionScope: ActionScope {
        ActionScope(instanceID: active.id, accountScope: historyAccountScope, token: activeChangeToken)
    }

    private func isCurrent(_ scope: ActionScope) -> Bool {
        scope == actionScope
    }

    @Published var activeChangeToken = 0
    private var refreshGeneration = UUID()
    private var refreshTask: Task<Void, Never>?
    private let sessionRefreshClock: SessionRefreshClock
    private var createGeneration = UUID()
    private func invalidateCreationNavigation() {
        createGeneration = UUID()
        creating = false
        homeTurnClaim.cancel()
        homeAttachmentIntent = nil
    }

    private func retainKnownCreatedSession(_ sid: String, instanceID: String,
                                           accountScope: String) {
        let persisted = CreatedSessionRecoveryStore.remember(
            sid, instanceID: instanceID, accountScope: accountScope)
        if instanceID == historyInstanceID && accountScope == historyAccountScope {
            if !sessions.contains(where: { $0.sessionId == sid }) {
                sessions.insert(.placeholder(id: sid), at: 0)
            }
            if !persisted {
                homeSendError = "会话已创建，但未能保存到设备；请刷新会话列表。"
            }
        }
    }

    private let sessionRefreshPolicy: SessionRefreshPolicy

    @Published private var openedSession: SessionSummary?

    var currentSession: SessionSummary? {
        guard let currentSessionID else { return nil }
        return sessions.first { $0.sessionId == currentSessionID }
            ?? (openedSession?.sessionId == currentSessionID ? openedSession : nil)
            ?? SessionSummary.placeholder(id: currentSessionID)
    }

    private func prepareTaskDerivedState() {
        guard taskDerivedDirty else { return }
        taskDerivedState.update(sessions: sessions, observations: sessionTaskObservations)
        taskDerivedDirty = false
    }

    var sessionTaskSummaries: [SessionTaskSummary] {
        prepareTaskDerivedState()
        return taskDerivedState.summaries
    }

    private func prepareVisibleTasks() {
        prepareTaskDerivedState()
        prepareTaskAcknowledgements()
        guard visibleTasksDirty else { return }
        let nextVisible = SessionTaskCenter.filteringAcknowledged(
            taskDerivedState.summaries,
            observations: sessionTaskObservations,
            acknowledgements: taskAcknowledgements)
        let tasksChanged = nextVisible != visibleTasks
        visibleTasks = nextVisible
        visibleByID = Dictionary(visibleTasks.map { ($0.sessionID, $0) },
                                 uniquingKeysWith: { first, _ in first })
        visibleHomeAll = SessionHomeSections(sessions: sessions, taskSummaries: visibleTasks)
        visibleHomePinned = SessionHomeSections(
            sessions: sessions.filter { $0.pinned == true },
            taskSummaries: visibleTasks)
        visibleTasksDirty = false
        if tasksChanged { visibleRevision &+= 1 }
    }

    func taskSummary(for sessionID: String) -> SessionTaskSummary? {
        prepareVisibleTasks()
        return visibleByID[sessionID]
    }

    func homeSections(pinnedOnly: Bool) -> SessionHomeSections {
        prepareVisibleTasks()
        return pinnedOnly ? visibleHomePinned : visibleHomeAll
    }

    var taskSummaryRevision: UInt64 {
        prepareVisibleTasks()
        return visibleRevision
    }
    var taskDerivationCount: UInt64 {
        prepareTaskDerivedState()
        return taskDerivedState.derivationCount
    }
    var homePartitionBuildCount: UInt64 {
        prepareTaskDerivedState()
        return taskDerivedState.homeBuildCount
    }

    func setSessionTaskSignals(_ signals: Set<SessionTaskSignal>, for sessionID: String) {
        let persisted = SessionTaskCenter.persistable(signals)
        let instance = historyInstanceID
        let account = historyAccountScope
        if persisted.isEmpty {
            requestTaskSignals = requestTaskSignals.filter { $0.sessionID != sessionID }
        }
        let previousSignals = sessionTaskObservations[sessionID]?.signals ?? []
        guard persisted != previousSignals else { return }
        if persisted.isEmpty {
            sessionTaskObservations.removeValue(forKey: sessionID)
        } else {
            sessionTaskObservations[sessionID] = SessionTaskObservation.updating(
                sessionTaskObservations[sessionID], signals: persisted)
        }
        persistSessionTaskObservations(
            sessionTaskObservations, instanceID: instance, accountScope: account)
        if persisted.contains(.recoveryIssue), !previousSignals.contains(.recoveryIssue) {
            let title = sessions.first { $0.sessionId == sessionID }?.displayTitle ?? ""
            notifyRecoveryIssue(sessionID: sessionID, title: title)
        }
    }

    private func setRequestTaskSignal(_ signal: SessionTaskSignal,
                                      sessionID: String, requestID: String?) {
        let updated = SessionRequestSignalLedger.arrived(
            signal, sessionID: sessionID, requestID: requestID,
            index: &requestTaskSignals,
            current: sessionTaskObservations[sessionID]?.signals ?? [])
        setSessionTaskSignals(updated, for: sessionID)
    }

    private func clearRequestTaskSignal(_ signal: SessionTaskSignal,
                                        sessionID: String, requestID: String?) {
        let updated = SessionRequestSignalLedger.resolved(
            signal, sessionID: sessionID, requestID: requestID,
            index: &requestTaskSignals,
            current: sessionTaskObservations[sessionID]?.signals ?? [])
        setSessionTaskSignals(updated, for: sessionID)
    }

    func openSession(_ session: SessionSummary) {
        guard !clearingHistory, !needsLogin else { return }
        invalidateCreationNavigation()
        homeSendError = nil
        openedSession = session
        currentSessionID = session.sessionId
        clearCompletion(sessionID: session.sessionId)
    }

    func unifiedCachedSessions(for instance: HermesInstance) -> [SessionSummary]? {
        guard instances.contains(where: { $0.id == instance.id && $0.baseURL == instance.baseURL })
        else { return nil }
        let endpoint = ChatHistoryIdentity.instanceID(id: instance.id, baseURL: instance.baseURL)
        let account = ChatHistoryIdentity.accountScope(instanceID: endpoint)
        if active.id == instance.id && active.baseURL == instance.baseURL {
            return hasLoadedSessions ? sessions : nil
        }
        return sessionListCache[endpoint + "|" + account]
    }

    func unifiedCachedSessionDate(for instance: HermesInstance) -> Date? {
        guard instances.contains(where: { $0.id == instance.id && $0.baseURL == instance.baseURL })
        else { return nil }
        let endpoint = ChatHistoryIdentity.instanceID(id: instance.id, baseURL: instance.baseURL)
        let account = ChatHistoryIdentity.accountScope(instanceID: endpoint)
        return sessionRefreshClock.lastSuccess(scope: endpoint + "|" + account)
    }

    func unifiedTaskObservations(for instance: HermesInstance) -> SessionTaskStore.LoadResult {
        guard instances.contains(where: {
            $0.id == instance.id && $0.baseURL == instance.baseURL
        }) else { return .missing }
        let endpoint = ChatHistoryIdentity.instanceID(id: instance.id, baseURL: instance.baseURL)
        let account = ChatHistoryIdentity.accountScope(instanceID: endpoint)
        if active.id == instance.id && active.baseURL == instance.baseURL {
            return damagedTaskStore ? .corrupt : .loaded(sessionTaskObservations)
        }
        return SessionTaskStore.inspect(instanceID: endpoint, accountScope: account)
    }

    @discardableResult
    func openSessionFromInstance(instanceID: UUID, endpointIdentity: String,
                                 accountScope: String, session: SessionSummary) -> Bool {
        guard !clearingHistory, !session.sessionId.isEmpty,
              let index = instances.firstIndex(where: {
                  $0.id == instanceID &&
                  ChatHistoryIdentity.instanceID(id: $0.id, baseURL: $0.baseURL) == endpointIdentity
              }),
              ChatHistoryIdentity.accountScope(instanceID: endpointIdentity) == accountScope
        else { return false }
        if index != activeIndex { switchTo(index) }
        guard active.id == instanceID, historyInstanceID == endpointIdentity,
              historyAccountScope == accountScope, !needsLogin else { return false }
        openSession(session)
        return currentSessionID == session.sessionId && openedSession?.sessionId == session.sessionId
    }

    func closeSession() {
        invalidateCreationNavigation()
        homeSendError = nil
        currentSessionID = nil
        openedSession = nil
        scheduleUnopenedSessionRecovery()
    }

    func setPresentationVisibility(appActive: Bool, conversationVisible: Bool) {
        let wasActive = appIsActive
        appIsActive = appActive
        conversationIsVisible = appActive && conversationVisible
        if !appActive {
            #if canImport(UIKit)
            conversationRuntimes.suspendAll()
            #endif
        } else if !wasActive {
            wakeUnopenedSessionRecovery()
        }
    }

    func wakeUnopenedSessionRecovery() {
        #if canImport(UIKit)
        wakeDetachedRuntimes()
        #endif
        scheduleUnopenedSessionRecovery()
    }

    private func recoveryObservations(instanceID: String, accountScope: String)
        -> [String: SessionTaskObservation]? {
        var rows: [String: SessionTaskObservation] = [:]
        if instanceID == historyInstanceID && accountScope == historyAccountScope {
            if !damagedTaskStore { rows = sessionTaskObservations }
        } else if case .loaded(let existing) = SessionTaskStore.inspect(
            instanceID: instanceID, accountScope: accountScope) {
            rows = existing
        }
        let discovery = LocalDataFileStore.inspectRecoverySessions(instanceID: instanceID, accountScope: accountScope)
        if !discovery.isHealthy {
            RuntimeLogRecorder.shared.recordApp(.warning, "recovery-index",
                "protected discovery incomplete; retained all existing observations")
        }
        for sessionID in discovery.sessions {
            if let previous = rows[sessionID] {
                if !previous.signals.contains(.recoveryTracked) {
                    rows[sessionID] = SessionTaskObservation.updating(previous,
                        signals: previous.signals.union([.recoveryTracked]),
                        at: Date(timeIntervalSince1970: previous.observedAt))
                }
            } else {
                rows[sessionID] = SessionTaskObservation(signals: [.recoveryTracked],
                    observedAt: Date(timeIntervalSince1970: 0))
            }
        }
        return rows
    }

    private func scheduleUnopenedSessionRecovery() {
        guard appIsActive, !clearingHistory else { return }
        var candidates: [DormantRuntimeAdmission.Candidate] = []
        let configured = instances
        for instance in configured {
            let selected = instance.id == active.id
            guard selected ? (!needsLogin && !needsInstanceSetup) :
                instance.backend == .gateway else { continue }
            guard instance.backend != .gateway || !instance.apiKey.isEmpty else { continue }
            let instanceID = ChatHistoryIdentity.instanceID(id: instance.id, baseURL: instance.baseURL)
            let account = ChatHistoryIdentity.accountScope(instanceID: instanceID)
            guard let rows = recoveryObservations(instanceID: instanceID, accountScope: account) else { continue }
            let unresolved = rows.filter { sessionID, observation in
                (!selected || currentSessionID != sessionID) &&
                !ownsRuntime(instanceID: instanceID, accountScope: account, sessionID: sessionID) &&
                DormantRuntimeAdmission.recoverySignal(for: observation) != nil
            }
            guard !unresolved.isEmpty else { continue }
            let backend = selected ? api : Self.makeBackend(for: instance)
            for (sessionID, observation) in unresolved {
                candidates.append(.init(key: .init(instanceID: instanceID,
                    accountScope: account, sessionID: sessionID),
                    observation: observation, api: backend))
            }
        }
        #if canImport(UIKit)
        let admissionLimit = max(1, 4 - conversationRuntimes.detached.count)
        #else
        let admissionLimit = 0
        #endif
        var admission = dormantAdmission
        admission.schedule(candidates: candidates, limit: admissionLimit, isEligible: { [weak self] key, signal, version in
            guard let self, self.appIsActive, !self.clearingHistory,
                  let original = configured.first(where: {
                      ChatHistoryIdentity.instanceID(id: $0.id, baseURL: $0.baseURL) == key.instanceID
                  }),
                  self.instances.contains(original),
                  ChatHistoryIdentity.accountScope(instanceID: key.instanceID) == key.accountScope
            else { return false }
            if self.historyInstanceID == key.instanceID && self.historyAccountScope == key.accountScope {
                guard !self.needsLogin, self.currentSessionID != key.sessionID else { return false }
            }
            guard !self.ownsRuntime(instanceID: key.instanceID, accountScope: key.accountScope,
                                    sessionID: key.sessionID) else { return false }
            guard let current = self.recoveryObservations(instanceID: key.instanceID,
                accountScope: key.accountScope)?[key.sessionID] else { return false }
            return current.signals.contains(signal) && current.version(for: signal) == version
        }, onRestore: { [weak self] candidate in
            #if canImport(UIKit)
            return self?.restoreDormantRuntime(candidate) ?? false
            #else
            return false
            #endif
        })
        dormantAdmission = admission
    }

    func resetRequestTaskSignalIndex() {
        requestTaskSignals.removeAll()
    }

    private var visibleSessionID: String? {
        guard appIsActive, conversationIsVisible else { return nil }
        return currentSessionID
    }

    private var canSuppressNotificationForVisibleConversation: Bool {
        appIsActive && conversationIsVisible
    }

    private var visibleNotificationSessionID: String? {
        canSuppressNotificationForVisibleConversation ? currentSessionID : nil
    }

    // MARK: - 模型目录

    func loadModels(force: Bool = false) async {
        if catalogLoading { return }
        if modelCatalog != nil && !force { return }
        let scope = actionScope
        let requestAPI = api
        catalogLoading = true
        defer { if isCurrent(scope) { catalogLoading = false } }
        do {
            let catalog = try await requestAPI.availableModels()
            guard isCurrent(scope) else { return }
            modelCatalog = catalog
        } catch {
            guard isCurrent(scope) else { return }
            errorText = HermesErrorPresentation.userMessage(for: error)
        }
    }

    func setModel(_ option: ModelOption, for sessionID: String) async -> Bool {
        guard !sessionActionBusy else { return false }
        lastArchiveUndo = []
        let scope = actionScope
        let requestAPI = api
        sessionActionBusy = true
        sessionActionError = nil
        defer { if isCurrent(scope) { sessionActionBusy = false } }
        do {
            try await requestAPI.setSessionModel(sessionID: sessionID,
                                                 model: option.model, provider: option.providerID)
            guard isCurrent(scope), !Task.isCancelled else { return false }
            let snapshot = try await requestAPI.history(sessionID: sessionID, before: nil)
            guard isCurrent(scope), !Task.isCancelled else { return false }
            try SessionModelConfirmation.verify(snapshot, sessionID: sessionID, option: option)
            invalidateListRefresh()
            loadingSessions = false
            applyModel(option, to: sessionID)
            return true
        } catch {
            guard isCurrent(scope) else { return false }
            sessionActionError = HermesErrorPresentation.userMessage(for: error)
            return false
        }
    }

    private func applyModel(_ option: ModelOption, to sessionID: String) {
        if let index = sessions.firstIndex(where: { $0.sessionId == sessionID }) {
            sessions[index] = sessions[index].withModel(option.model)
        }
        if openedSession?.sessionId == sessionID {
            openedSession = openedSession?.withModel(option.model)
        }
    }

    // MARK: - 会话操作

    private func performSessionAction(
        clearUndo: Bool = true,
        operation: (GatewayBackend) async throws -> Void,
        apply: () -> Void
    ) async -> Bool {
        guard !sessionActionBusy else { return false }
        if clearUndo { lastArchiveUndo = [] }
        let scope = actionScope
        let requestAPI = api
        sessionActionBusy = true
        sessionActionError = nil
        defer { if isCurrent(scope) { sessionActionBusy = false } }
        do {
            try await operation(requestAPI)
            guard isCurrent(scope) else { return false }
            invalidateListRefresh()
            loadingSessions = false
            apply()
            return true
        } catch {
            guard isCurrent(scope) else { return false }
            sessionActionError = HermesErrorPresentation.userMessage(for: error)
            return false
        }
    }

    func rename(sessionID: String, title: String) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        _ = await performSessionAction {
            try await $0.renameSession(sessionID: sessionID, title: trimmed)
        } apply: {
            if let index = sessions.firstIndex(where: { $0.sessionId == sessionID }) {
                sessions[index] = sessions[index].withTitle(trimmed)
            }
            if openedSession?.sessionId == sessionID { openedSession = openedSession?.withTitle(trimmed) }
        }
    }

    func togglePin(sessionID: String) async {
        let current = sessions.first { $0.sessionId == sessionID }
        let next = !(current?.pinned ?? false)
        _ = await performSessionAction {
            try await $0.setSessionPinned(sessionID: sessionID, pinned: next)
        } apply: {
            if let index = sessions.firstIndex(where: { $0.sessionId == sessionID }) {
                sessions[index] = sessions[index].withPinned(next)
            }
        }
    }

    func archive(sessionID: String) async {
        guard supportsArchive else {
            sessionActionError = Self.archiveUnsupportedMessage
            return
        }
        let title = sessions.first { $0.sessionId == sessionID }?.displayTitle
            ?? (openedSession?.sessionId == sessionID ? openedSession?.displayTitle : nil)
            ?? "该会话"
        _ = await performSessionAction {
            try await $0.setSessionArchived(sessionID: sessionID, archived: true)
        } apply: {
            if currentSessionID == sessionID { currentSessionID = nil }
            sessions.removeAll { $0.sessionId == sessionID }
            dropTaskAcknowledgements(sessionID: sessionID)
            lastArchiveUndo = [ArchiveUndoTarget(sessionID: sessionID, title: title)]
        }
    }

    func restore(sessionID: String) async {
        let restored = await performSessionAction(clearUndo: false) {
            try await $0.setSessionArchived(sessionID: sessionID, archived: false)
        } apply: {
            lastArchiveUndo.removeAll { $0.sessionID == sessionID }
        }
        if restored { await refresh() }
    }

    func undoArchive() async {
        let targets = lastArchiveUndo
        guard !targets.isEmpty, !sessionActionBusy else { return }
        let scope = actionScope
        let requestAPI = api
        sessionActionBusy = true
        sessionActionError = nil
        defer { if isCurrent(scope) { sessionActionBusy = false } }
        var firstError: String?
        var failed = 0
        for target in targets {
            guard isCurrent(scope), !Task.isCancelled else { return }
            do {
                try await requestAPI.setSessionArchived(sessionID: target.sessionID, archived: false)
            } catch {
                failed += 1
                if firstError == nil {
                    firstError = HermesErrorPresentation.userMessage(for: error)
                }
                continue
            }
            guard isCurrent(scope) else { return }
            lastArchiveUndo.removeAll { $0.sessionID == target.sessionID }
        }
        guard isCurrent(scope) else { return }
        sessionActionError = batchError(firstError, failed: failed, total: targets.count)
        guard failed < targets.count else { return }
        invalidateListRefresh()
        await refresh()
    }

    func delete(sessionID: String) async {
        guard !sessionActionBusy else { return }
        lastArchiveUndo = []
        let scope = actionScope
        let requestAPI = api
        let instanceID = historyInstanceID
        let accountScope = historyAccountScope
        let cache = ChatHistoryStore(instanceID: instanceID, sessionID: sessionID,
                                     accountScope: accountScope)
        sessionActionBusy = true
        sessionActionError = nil
        defer { if isCurrent(scope) { sessionActionBusy = false } }
        do {
            try await requestAPI.deleteSession(sessionID: sessionID)
            discardLocalState(for: sessionID, instanceID: instanceID, accountScope: accountScope)
            guard isCurrent(scope) else {
                trackCleanup(Task { [weak self] in
                let result = await cache.remove()
                self?.recordHistoryCleanupResult(result)
            })
                return
            }
            invalidateListRefresh()
            loadingSessions = false
            if currentSessionID == sessionID { currentSessionID = nil }
            sessions.removeAll { $0.sessionId == sessionID }
            dropTaskAcknowledgements(sessionID: sessionID)
            trackCleanup(Task { [weak self] in
                let result = await cache.remove()
                self?.recordHistoryCleanupResult(result)
            })
        } catch {
            guard isCurrent(scope) else { return }
            sessionActionError = HermesErrorPresentation.userMessage(for: error)
        }
    }

    // MARK: - 批量会话操作（列表多选）

    private func batchError(_ firstError: String?, failed: Int, total: Int) -> String? {
        guard let firstError else { return nil }
        return failed >= total ? firstError : "\(failed) 个失败：\(firstError)"
    }

    private func performSessionBatch(
        ids: [String],
        clearUndo: Bool = true,
        operation: (GatewayBackend, String) async throws -> Void,
        apply: (Set<String>) -> Void
    ) async -> BatchActionResult {
        guard !ids.isEmpty else { return BatchActionResult(succeeded: 0, failed: 0) }
        guard !sessionActionBusy else {
            return BatchActionResult(succeeded: 0, failed: ids.count)
        }
        if clearUndo { lastArchiveUndo = [] }
        let scope = actionScope
        let requestAPI = api
        sessionActionBusy = true
        sessionActionError = nil
        defer { if isCurrent(scope) { sessionActionBusy = false } }
        var succeeded: Set<String> = []
        var failed = 0
        var firstError: String?
        for id in ids {
            guard isCurrent(scope), !Task.isCancelled else { break }
            do {
                try await operation(requestAPI, id)
                guard isCurrent(scope) else { break }
                succeeded.insert(id)
            } catch {
                failed += 1
                if firstError == nil {
                    firstError = HermesErrorPresentation.userMessage(for: error)
                }
            }
        }
        guard isCurrent(scope) else {
            return BatchActionResult(succeeded: succeeded.count, failed: failed)
        }
        if !succeeded.isEmpty {
            invalidateListRefresh()
            apply(succeeded)
        }
        sessionActionError = batchError(firstError, failed: failed, total: ids.count)
        await refresh()
        return BatchActionResult(succeeded: succeeded.count, failed: failed)
    }

    func archiveSessions(ids: [String]) async -> BatchActionResult {
        guard !ids.isEmpty else { return BatchActionResult(succeeded: 0, failed: 0) }
        guard supportsArchive else {
            sessionActionError = Self.archiveUnsupportedMessage
            return BatchActionResult(succeeded: 0, failed: ids.count)
        }
        let targets = ids.map { id in
            let title = sessions.first { $0.sessionId == id }?.displayTitle
                ?? (openedSession?.sessionId == id ? openedSession?.displayTitle : nil)
                ?? "该会话"
            return ArchiveUndoTarget(sessionID: id, title: title)
        }
        let titles = Dictionary(
            targets.map { ($0.sessionID, $0.title) },
            uniquingKeysWith: { first, _ in first })
        lastArchiveUndo = []
        return await performSessionBatch(
            ids: ids,
            clearUndo: false,
            operation: { api, id in
                try await api.setSessionArchived(sessionID: id, archived: true)
            },
            apply: { removed in
                if let currentSessionID, removed.contains(currentSessionID) {
                    self.currentSessionID = nil
                }
                sessions.removeAll { removed.contains($0.sessionId) }
                dropTaskAcknowledgements(sessionIDs: removed)
                lastArchiveUndo = ids.filter { removed.contains($0) }.map {
                    ArchiveUndoTarget(sessionID: $0, title: titles[$0]!)
                }
            })
    }

    func deleteSessions(ids: [String]) async -> BatchActionResult {
        let instanceID = historyInstanceID
        let accountScope = historyAccountScope
        return await performSessionBatch(
            ids: ids,
            operation: { api, id in
                try await api.deleteSession(sessionID: id)
                discardLocalState(for: id, instanceID: instanceID, accountScope: accountScope)
                let cache = ChatHistoryStore(
                    instanceID: instanceID, sessionID: id, accountScope: accountScope)
                self.trackCleanup(Task { [weak self] in
                    let result = await cache.remove()
                    self?.recordHistoryCleanupResult(result)
                })
            },
            apply: { removed in
                if let currentSessionID, removed.contains(currentSessionID) {
                    self.currentSessionID = nil
                }
                sessions.removeAll { removed.contains($0.sessionId) }
                dropTaskAcknowledgements(sessionIDs: removed)
            })
    }

    func setPinned(_ pinned: Bool, ids: [String]) async -> BatchActionResult {
        await performSessionBatch(
            ids: ids,
            operation: { api, id in
                try await api.setSessionPinned(sessionID: id, pinned: pinned)
            },
            apply: { pinnedIDs in
                for index in sessions.indices where pinnedIDs.contains(sessions[index].sessionId) {
                    sessions[index] = sessions[index].withPinned(pinned)
                }
            })
    }

    func branch(sessionID: String, keepCount: Int?) async {
        guard !sessionActionBusy else { return }
        lastArchiveUndo = []
        let scope = actionScope
        let requestAPI = api
        sessionActionBusy = true
        sessionActionError = nil
        defer { if isCurrent(scope) { sessionActionBusy = false } }
        do {
            let newID = try await requestAPI.forkSession(sessionID: sessionID, keepCount: keepCount)
            guard isCurrent(scope), currentSessionID == sessionID else { return }
            currentSessionID = newID
            await refresh()
        } catch {
            guard isCurrent(scope) else { return }
            sessionActionError = HermesErrorPresentation.userMessage(for: error)
        }
    }

    var active: HermesInstance { instances[activeIndex] }
    private(set) var api: GatewayBackend
    private let credentialStorage: any InstanceCredentialStorage
    @Published private(set) var clearingHistory = false

    var supportsArchive: Bool { api.capabilities.canArchive }

    static let archiveUnsupportedMessage =
        "当前服务端不支持在 App 内查看和恢复归档会话，因此暂不提供归档操作。"

    static let unconfiguredInstanceMessage =
        "尚未配置实例，请在设置中添加网关地址与密钥。"

    static let missingAPIKeyMessage =
        "尚未填写网关 API 密钥，请在设置中填写后下拉刷新。"

    private var scopeRefreshTask: Task<Void, Never>?
    private var historyCleanupTasks: [Task<Void, Never>] = []

    private func publishRouteScope() {
        #if canImport(SwiftUI)
        ChatRouteScope.current =
            "\(historyInstanceID)|\(historyAccountScope)|\(activeChangeToken)"
        #endif
    }

    private func cancelScopeRefresh() {
        scopeRefreshTask?.cancel()
        scopeRefreshTask = nil
    }

    private func trackCleanup(_ task: Task<Void, Never>) {
        historyCleanupTasks.append(task)
        if historyCleanupTasks.count > 8 {
            historyCleanupTasks.removeFirst(historyCleanupTasks.count - 8)
        }
    }

    var historyInstanceID: String {
        ChatHistoryIdentity.instanceID(id: active.id, baseURL: active.baseURL)
    }

    var historyAccountScope: String {
        ChatHistoryIdentity.accountScope(instanceID: historyInstanceID)
    }

    // MARK: - 会话完成标记（本地）

    private var completedDefaultsKey: String {
        let parts = [historyInstanceID, historyAccountScope]
        let digest = (try? JSONEncoder().encode(parts))?.base64EncodedString() ?? ""
        return "HermesSessions.completed.v1." + digest
    }

    private func loadCompletions() {
        completedSessionIDs = Set(UserDefaults.standard.stringArray(forKey: completedDefaultsKey) ?? [])
    }

    private func loadSessionTasks() {
        switch SessionTaskStore.inspect(instanceID: historyInstanceID,
                                        accountScope: historyAccountScope) {
        case .missing:
            damagedTaskStore = false
            sessionTaskObservations = [:]
            sessionTaskPersistenceWarning = nil
        case .loaded(let rows):
            damagedTaskStore = false
            sessionTaskObservations = rows
            sessionTaskPersistenceWarning = nil
        case .corrupt:
            damagedTaskStore = true
            sessionTaskObservations = [:]
            sessionTaskPersistenceWarning =
                "任务状态记录损坏，已保留原始数据。不会静默覆盖；可在侧栏选择清除损坏记录。"
            RuntimeLogRecorder.shared.recordApp(.error, "task-store", "task observation decode failed")
        }
    }

    var hasDamagedTaskStore: Bool { damagedTaskStore }

    func clearDamagedTaskStore() {
        guard damagedTaskStore else { return }
        SessionTaskStore.remove(instanceID: historyInstanceID, accountScope: historyAccountScope)
        loadSessionTasks()
    }

    // MARK: - 任务确认（本地）

    private var taskAckDefaultsKey: String {
        Self.taskAckDefaultsKey(instanceID: historyInstanceID, accountScope: historyAccountScope)
    }

    private static func taskAckDefaultsKey(instanceID: String, accountScope: String) -> String {
        let parts = [instanceID, accountScope]
        let digest = (try? JSONEncoder().encode(parts))?.base64EncodedString() ?? ""
        return "HermesTaskAck.v1." + digest
    }

    private func removeTaskAcknowledgements(instanceID: String, accountScope: String) {
        UserDefaults.standard.removeObject(
            forKey: Self.taskAckDefaultsKey(instanceID: instanceID, accountScope: accountScope))
        if instanceID == historyInstanceID && accountScope == historyAccountScope {
            taskAcknowledgements = []
        }
    }

    private func prepareTaskAcknowledgements() {
        guard taskAckDirty || !taskAckLoaded else { return }
        taskAckDirty = false
        taskAckLoaded = true
        guard let data = UserDefaults.standard.data(forKey: taskAckDefaultsKey),
              let decoded = try? JSONDecoder().decode([TaskAcknowledgement].self, from: data) else {
            taskAcknowledgements = []
            return
        }
        let pruned = TaskAcknowledgement.pruning(decoded, now: Date().timeIntervalSince1970)
        taskAcknowledgements = pruned
        if pruned.count != decoded.count { persistTaskAcknowledgements() }
    }

    @discardableResult
    private func persistTaskAcknowledgements() -> Bool {
        let key = taskAckDefaultsKey
        if taskAcknowledgements.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
            let succeeded = UserDefaults.standard.data(forKey: key) == nil
            taskAcknowledgementWarning = succeeded ? nil : "任务确认清除失败，重启后可能重新显示。"
            return succeeded
        }
        guard let data = try? JSONEncoder().encode(taskAcknowledgements) else {
            taskAcknowledgementWarning = "任务确认编码失败，当前结果尚未保存。"
            RuntimeLogRecorder.shared.recordApp(.error, "task-ack", "encoding failed")
            return false
        }
        UserDefaults.standard.set(data, forKey: key)
        let succeeded = UserDefaults.standard.data(forKey: key) == data
        taskAcknowledgementWarning = succeeded ? nil : "任务确认保存失败，重启后可能重新显示。"
        if !succeeded {
            RuntimeLogRecorder.shared.recordApp(.error, "task-ack", "readback mismatch")
        }
        return succeeded
    }

    func acknowledgeTask(sessionID: String, signal: SessionTaskSignal) {
        guard TaskAcknowledgement.isAcknowledgeable(signal) else { return }
        guard let observation = sessionTaskObservations[sessionID],
              observation.signals.contains(signal) else { return }
        prepareTaskAcknowledgements()
        let exists = taskAcknowledgements.contains {
            $0.sessionID == sessionID && $0.signal == signal
                && $0.observedAt == observation.version(for: signal)
        }
        guard !exists else { return }
        let now = Date().timeIntervalSince1970
        taskAcknowledgements.append(
            TaskAcknowledgement(sessionID: sessionID, signal: signal,
                                observedAt: observation.version(for: signal), acknowledgedAt: now))
        taskAcknowledgements = TaskAcknowledgement.pruning(taskAcknowledgements, now: now)
        taskDerivedDirty = true
        persistTaskAcknowledgements()
    }

    func undoTaskAcknowledgement(_ acknowledgement: TaskAcknowledgement) {
        prepareTaskAcknowledgements()
        let next = TaskAcknowledgement.removing(acknowledgement, from: taskAcknowledgements)
        guard next.count != taskAcknowledgements.count else { return }
        taskAcknowledgements = next
        taskDerivedDirty = true
        persistTaskAcknowledgements()
    }

    private func dropTaskAcknowledgements(sessionID: String) {
        dropTaskAcknowledgements(sessionIDs: [sessionID])
    }

    private func dropTaskAcknowledgements(sessionIDs: Set<String>) {
        guard !sessionIDs.isEmpty else { return }
        prepareTaskAcknowledgements()
        let next = taskAcknowledgements.filter { !sessionIDs.contains($0.sessionID) }
        guard next.count != taskAcknowledgements.count else { return }
        taskAcknowledgements = next
        taskDerivedDirty = true
        persistTaskAcknowledgements()
    }

    private func resetTaskAcknowledgements() {
        taskAcknowledgements = []
        taskAcknowledgementWarning = nil
        taskAckDirty = true
        taskAckLoaded = false
        taskDerivedDirty = true
    }

    var visibleTaskSummaries: [SessionTaskSummary] {
        prepareVisibleTasks()
        return visibleTasks
    }

    var acknowledgedTaskEntries: [TaskAcknowledgement] {
        prepareTaskAcknowledgements()
        guard !taskAcknowledgements.isEmpty else { return [] }
        return taskAcknowledgements.sorted { $0.acknowledgedAt > $1.acknowledgedAt }
    }

    private func persistCompletions() {
        let key = completedDefaultsKey
        if completedSessionIDs.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(Array(completedSessionIDs), forKey: key)
        }
    }

    private func markCompletions(previous: [SessionSummary], next: [SessionSummary]) {
        guard !previous.isEmpty else { return }
        var streamingBefore: [String: Bool] = [:]
        for item in previous { streamingBefore[item.sessionId] = item.isStreaming == true }
        let open = visibleNotificationSessionID
        var changed = false
        for item in next where item.sessionId != open
            && streamingBefore[item.sessionId] == true
            && item.isStreaming != true {
            if completedSessionIDs.insert(item.sessionId).inserted {
                changed = true
                notifyRunFinished(sessionID: item.sessionId, title: item.displayTitle)
            }
        }
        if changed { persistCompletions() }
    }

    private func notifyRunFinished(sessionID: String, title: String) {
        let settings = TaskNotificationPlanner.Settings(
            approvalEnabled: NotificationPreference.approval,
            clarifyEnabled: NotificationPreference.clarify,
            finishedEnabled: NotificationPreference.finished,
            recoveryEnabled: NotificationPreference.recovery)
        guard let notification = TaskNotificationPlanner.finished(
            runID: nil, sessionID: sessionID, title: title,
            settings: settings, foregroundSessionID: visibleNotificationSessionID,
            appActive: canSuppressNotificationForVisibleConversation,
            instanceID: historyInstanceID, accountScope: historyAccountScope) else { return }
        let sound = NotificationPreference.sound
        let deliverer = notifier
        Task { await deliverer.deliver(notification, sound: sound) }
    }

    private func notifyRecoveryIssue(sessionID: String, title: String) {
        let settings = TaskNotificationPlanner.Settings(
            approvalEnabled: NotificationPreference.approval,
            clarifyEnabled: NotificationPreference.clarify,
            finishedEnabled: NotificationPreference.finished,
            recoveryEnabled: NotificationPreference.recovery)
        guard let notification = TaskNotificationPlanner.recovery(
            sessionID: sessionID, title: title,
            settings: settings, foregroundSessionID: visibleNotificationSessionID,
            appActive: canSuppressNotificationForVisibleConversation,
            instanceID: historyInstanceID, accountScope: historyAccountScope) else { return }
        let sound = NotificationPreference.sound
        let deliverer = notifier
        Task { await deliverer.deliver(notification, sound: sound) }
    }

    func approvalArrived(sessionID: String, requestID: String?) {
        setRequestTaskSignal(.waitingForApproval, sessionID: sessionID,
                             requestID: requestID)
        let settings = TaskNotificationPlanner.Settings(
            approvalEnabled: NotificationPreference.approval,
            clarifyEnabled: NotificationPreference.clarify,
            finishedEnabled: NotificationPreference.finished,
            recoveryEnabled: NotificationPreference.recovery)
        let title = sessions.first { $0.sessionId == sessionID }?.displayTitle ?? ""
        guard let notification = TaskNotificationPlanner.approval(
            requestID: requestID, sessionID: sessionID, title: title,
            settings: settings, foregroundSessionID: visibleNotificationSessionID,
            appActive: canSuppressNotificationForVisibleConversation,
            instanceID: historyInstanceID, accountScope: historyAccountScope) else { return }
        rememberPendingRequestNotification(notification, kind: "approval",
                                            sessionID: sessionID, requestID: requestID)
        let sound = NotificationPreference.sound
        let deliverer = notifier
        Task { await deliverer.deliver(notification, sound: sound) }
    }

    func clarifyArrived(sessionID: String, requestID: String?) {
        setRequestTaskSignal(.waitingForClarify, sessionID: sessionID,
                             requestID: requestID)
        let settings = TaskNotificationPlanner.Settings(
            approvalEnabled: NotificationPreference.approval,
            clarifyEnabled: NotificationPreference.clarify,
            finishedEnabled: NotificationPreference.finished,
            recoveryEnabled: NotificationPreference.recovery)
        let title = sessions.first { $0.sessionId == sessionID }?.displayTitle ?? ""
        guard let notification = TaskNotificationPlanner.clarify(
            requestID: requestID, sessionID: sessionID, title: title,
            settings: settings, foregroundSessionID: visibleNotificationSessionID,
            appActive: canSuppressNotificationForVisibleConversation,
            instanceID: historyInstanceID, accountScope: historyAccountScope) else { return }
        rememberPendingRequestNotification(notification, kind: "clarify",
                                            sessionID: sessionID, requestID: requestID)
        let sound = NotificationPreference.sound
        let deliverer = notifier
        Task { await deliverer.deliver(notification, sound: sound) }
    }

    private func requestKey(kind: String, sessionID: String, requestID: String?) -> String {
        (requestID ?? "") + "\u{0}" + sessionID + "\u{0}" + kind
    }

    private func rememberPendingRequestNotification(_ notification: TaskNotification,
                                                     kind: String, sessionID: String,
                                                     requestID: String?) {
        let key = requestKey(kind: kind, sessionID: sessionID, requestID: requestID)
        pendingRequestNotificationIDs[key, default: []].insert(notification.stableID)
    }

    private func removeRequestNotification(kind: String, sessionID: String,
                                           requestID: String?) {
        let stableID = TaskNotificationPlanner.requestIdentifier(
            kind: kind, requestID: requestID, sessionID: sessionID,
            instanceID: historyInstanceID, accountScope: historyAccountScope)
        let key = requestKey(kind: kind, sessionID: sessionID, requestID: requestID)
        let identifiers = pendingRequestNotificationIDs.removeValue(forKey: key) ?? [stableID]
        let deliverer = notifier
        Task {
            for identifier in identifiers {
                await deliverer.remove(identifier: identifier)
            }
        }
    }

    func approvalResolved(sessionID: String, requestID: String?) {
        clearRequestTaskSignal(.waitingForApproval, sessionID: sessionID,
                               requestID: requestID)
        removeRequestNotification(kind: "approval", sessionID: sessionID,
                                  requestID: requestID)
    }

    func clarifyResolved(sessionID: String, requestID: String?) {
        clearRequestTaskSignal(.waitingForClarify, sessionID: sessionID,
                               requestID: requestID)
        removeRequestNotification(kind: "clarify", sessionID: sessionID,
                                  requestID: requestID)
    }

    func clearCompletion(sessionID: String) {
        guard completedSessionIDs.remove(sessionID) != nil else { return }
        persistCompletions()
    }

    func clearAllCompletions() {
        completedSessionIDs = []
        persistCompletions()
    }

    private func resetScopeView(clearMarkdownCache: Bool = true) {
        cancelScopeRefresh()
        invalidateListRefresh()
        createGeneration = UUID()
        creating = false
        loadingSessions = false
        currentSessionID = nil
        openedSession = nil
        pendingFork = nil
        lastArchiveUndo = []
        modelCatalog = nil
        catalogLoading = false
        sessionActionBusy = false
        sessionActionError = nil
        resetRequestTaskSignalIndex()
        lastSessionRefresh = sessionRefreshClock.lastSuccess(
            scope: historyInstanceID + "|" + historyAccountScope)
        activeChangeToken &+= 1
        if clearMarkdownCache {
            #if canImport(UIKit)
            ChatMarkdownParser.clearCache()
            #endif
        }
        publishRouteScope()
    }

    private func retireHistoryAccount() {
        let instance = historyInstanceID
        #if canImport(UIKit)
        conversationRuntimes.retireScope(instanceID: instance)
        #endif
        let previous = ChatHistoryIdentity.rotate(instanceID: instance)
        GatewayRunStore.removeAll(instanceID: instance, accountScope: previous)
        api = Self.makeBackend(for: active)
        loadCompletions()
        loadSessionTasks()
        resetTaskAcknowledgements()
        forgetSessionList(scope: instance + "|" + previous)
        sessions = []
        hasLoadedSessions = false
        resetScopeView()
        ImageRatioStore.shared.remove(scope: instance + "|" + previous)
        ChatAttachmentPlaceholderStore.shared.removeScope(instance + "|" + previous)
        RecentModelStore.shared.remove(scope: instance + "|" + previous)
        sessionRefreshClock.remove(scope: instance + "|" + previous)
        recordCleanupResult(ChatDraftStore.removeAll(
            instanceID: instance, accountScope: previous))
        ChatReadingPositionStore.removeAll(instanceID: instance, accountScope: previous)
        ChatReaderPositionStore.removeAll(instanceID: instance, accountScope: previous)
        ChatCellStateStore.removeAll(instanceID: instance, accountScope: previous)
        SessionTaskStore.remove(instanceID: instance, accountScope: previous)
        trackCleanup(Task { [weak self] in
            let result = await ChatHistoryStore.remove(instanceID: instance, accountScope: previous)
            self?.recordHistoryCleanupResult(result)
        })
    }

    func clearCachedHistory() async {
        guard !clearingHistory else { return }
        let instance = historyInstanceID
        let account = historyAccountScope
        let scope = instance + "|" + account
        clearingHistory = true
        #if canImport(UIKit)
        conversationRuntimes.retireScope(instanceID: instance, accountScope: account)
        #endif
        forgetSessionList(scope: scope)
        resetScopeView()
        ImageRatioStore.shared.remove(scope: scope)
        ChatAttachmentPlaceholderStore.shared.removeScope(scope)
        RecentModelStore.shared.remove(scope: scope)
        sessionRefreshClock.remove(scope: scope)
        recordCleanupResult(ChatDraftStore.removeAll(
            instanceID: instance, accountScope: account))
        ChatReadingPositionStore.removeAll(instanceID: instance, accountScope: account)
        ChatReaderPositionStore.removeAll(instanceID: instance, accountScope: account)
        ChatCellStateStore.removeAll(instanceID: instance, accountScope: account)
        SessionTaskStore.remove(instanceID: instance, accountScope: account)
        removeTaskAcknowledgements(instanceID: instance, accountScope: account)
        taskAckDirty = true
        taskAckLoaded = false
        sessionTaskPersistenceWarning = nil
        sessionTaskObservations = [:]
        let historyCleanup = await ChatHistoryStore.remove(
            instanceID: instance, accountScope: account)
        recordHistoryCleanupResult(historyCleanup)
        clearingHistory = false
        resetRequestTaskSignalIndex()
    }

    private func discardLocalState(for sessionID: String, instanceID: String, accountScope: String) {
        #if canImport(UIKit)
        conversationRuntimes.retire(.init(instanceID: instanceID,
            accountScope: accountScope, sessionID: sessionID))
        #endif
        recordCleanupResult(ChatDraftStore.removeSession(
            instanceID: instanceID, accountScope: accountScope, sessionID: sessionID))
        ChatReadingPositionStore(instanceID: instanceID, accountScope: accountScope,
                                 sessionID: sessionID).remove()
        ChatReaderPositionStore(instanceID: instanceID, accountScope: accountScope,
                                sessionID: sessionID).remove()
        ChatCellStateStore(instanceID: instanceID, accountScope: accountScope,
                           sessionID: sessionID).remove()
        if instanceID == historyInstanceID && accountScope == historyAccountScope {
            sessionTaskObservations.removeValue(forKey: sessionID)
            persistSessionTaskObservations(
                sessionTaskObservations,
                instanceID: instanceID,
                accountScope: accountScope
            )
        }
    }

    static func makeBackend(for instance: HermesInstance) -> GatewayBackend {
        let primary = instance.backend == .gateway
            ? normalizedBaseURL(instance.baseURL) : nil
        let endpoint = primary ?? HermesInstance.invalidPlaceholderBaseURL
        let identity = ChatHistoryIdentity.instanceID(id: instance.id, baseURL: instance.baseURL)
        let accountScope = ChatHistoryIdentity.accountScope(instanceID: identity)
        return GatewayBackend(gatewayBaseURL: URL(string: endpoint)!,
                              apiKey: primary == nil ? "" : instance.apiKey,
                              gatewayDataPath: instance.gatewayDataPath,
                              recoveryScope: identity + "|" + accountScope)
    }

    static func normalizedBaseURL(_ raw: String) -> String? {
        var u = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while u.hasSuffix("/") { u.removeLast() }
        guard var c = URLComponents(string: u),
              let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = c.host, !host.isEmpty,
              c.user == nil, c.password == nil,
              !c.path.split(separator: "/", omittingEmptySubsequences: true).contains("..") else {
            return nil
        }
        if scheme == "http" && !isLocalHost(host) { return nil }
        c.query = nil
        c.fragment = nil
        return c.string
    }

    static func isLocalHost(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" || h.hasSuffix(".local") { return true }
        let parts = h.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        let a = parts[0], b = parts[1]
        return a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168) || a == 127
    }

    init(credentials: any InstanceCredentialStorage = InstanceCredentialStore(),
         sessionRefreshPolicy: SessionRefreshPolicy = .standard,
         sessionRefreshClock: SessionRefreshClock = SessionRefreshClock(),
         notifier: (any TaskNotificationDelivering)? = nil) {
        credentialStorage = credentials
        self.sessionRefreshPolicy = sessionRefreshPolicy
        self.sessionRefreshClock = sessionRefreshClock
        self.notifier = notifier ?? SystemNotificationDeliverer.shared
        let loaded = InstanceStore.loadResult(credentials: credentials)
        let list = loaded.instances
        instances = list
        let storedID = InstanceStore.activeID
        let idx = list.firstIndex { $0.id == storedID } ?? 0
        activeIndex = idx
        api = Self.makeBackend(for: list[idx])
        errorText = loaded.warning
        credentialWarning = loaded.warning
        let initialInstance = ChatHistoryIdentity.instanceID(id: list[idx].id, baseURL: list[idx].baseURL)
        lastSessionRefresh = sessionRefreshClock.lastSuccess(
            scope: initialInstance + "|" + ChatHistoryIdentity.accountScope(instanceID: initialInstance))
        loadCompletions()
        loadSessionTasks()
        resetTaskAcknowledgements()
        publishRouteScope()
        RuntimeLogRecorder.shared.configureAppScope(
            instanceID: historyInstanceID, accountScope: historyAccountScope)
    }

    func switchTo(_ index: Int) {
        switchTo(index, snapshotDeparting: true)
    }

    private func switchTo(_ index: Int, snapshotDeparting: Bool) {
        guard instances.indices.contains(index) else { return }
        homeTurnClaim.cancel()
        homeAttachmentIntent = nil
        homeSendError = nil
        if snapshotDeparting && hasLoadedSessions && instances.indices.contains(activeIndex) {
            rememberSessionList(sessions, scope: sessionListScopeKey)
        }
        #if canImport(UIKit)
        if snapshotDeparting && instances.indices.contains(activeIndex) {
            let instance = historyInstanceID
            let account = historyAccountScope
            for (key, model) in conversationRuntimes.all
            where key.instanceID == instance && key.accountScope == account {
                recordRuntimeSignals(model, key: key, handoff: true)
            }
            conversationRuntimes.detachScope(instanceID: instance, accountScope: account)
        }
        #endif
        activeIndex = index
        ImageRatioStore.shared.preload(scope: historyInstanceID + "|" + historyAccountScope)
        RuntimeLogRecorder.shared.configureAppScope(
            instanceID: historyInstanceID, accountScope: historyAccountScope)
        InstanceStore.activeID = instances[index].id
        api = Self.makeBackend(for: instances[index])
        loadCompletions()
        loadSessionTasks()
        resetTaskAcknowledgements()
        let remembered = sessionListCache[sessionListScopeKey]
        sessions = remembered ?? []
        hasLoadedSessions = remembered != nil
        needsLogin = false
        errorText = nil
        resetScopeView()
        scopeRefreshTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.refresh()
        }
    }

    enum AddInstanceResult {
        case success
        case failure(String)
    }

    @discardableResult
    func addInstance(name: String, url: String, backend: BackendKind = .gateway,
                     apiKey: String = "", webuiBaseURL: String = "",
                     gatewayDataPath: String = "") -> AddInstanceResult {
        func fail(_ message: String) -> AddInstanceResult {
            errorText = message
            return .failure(message)
        }
        guard let primary = Self.validatedInstanceURL(url) else {
            return fail("请输入有效的实例地址（HTTP/HTTPS，不含账号密码、查询参数、锚点或路径穿越）。")
        }
        guard backend == .gateway, webuiBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return fail("仅支持直连 Hermes Gateway。")
        }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if backend == .gateway, key.isEmpty {
            return fail("网关实例必须填写访问密钥。")
        }
        if apiKey.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            return fail("API 密钥不能包含换行或控制字符。")
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let dataPath: String = {
            let raw = gatewayDataPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if backend != .gateway { return "" }
            if raw.isEmpty { return "/opt/data" }
            return raw.hasPrefix("/") ? raw : "/" + raw
        }()
        let newInstance = HermesInstance(name: trimmedName.isEmpty ? primary : trimmedName,
                                        baseURL: primary, backend: backend,
                                        apiKey: key, webuiBaseURL: "",
                                        gatewayDataPath: dataPath)
        let replacingSetup = instances.count == 1 && instances[0].baseURL.isEmpty
            && instances[0].apiKey.isEmpty
        let updated = replacingSetup ? [newInstance] : instances + [newInstance]
        do {
            let warning = try InstanceStore.save(updated, credentials: credentialStorage)
            instances = updated
            if replacingSetup { switchTo(0, snapshotDeparting: false) }
            errorText = warning
            credentialWarning = InstanceStore.loadResult(credentials: credentialStorage).warning ?? warning
        } catch {
            return fail("无法安全保存实例：\(HermesErrorPresentation.userMessage(for: error))")
        }
        return .success
    }

    @discardableResult
    func editInstance(id: UUID, name: String, url: String,
                      replacementAPIKey: String = "",
                      gatewayDataPath: String = "") async -> AddInstanceResult {
        func fail(_ message: String) -> AddInstanceResult {
            errorText = message
            return .failure(message)
        }
        guard let index = instances.firstIndex(where: { $0.id == id }) else {
            return fail("实例不存在，原配置未更改。")
        }
        let initial = instances
        let old = initial[index]
        guard old.backend == .gateway else {
            return fail("旧实例配置及本地数据已保留，请添加新的 Gateway 实例。")
        }
        let token = activeChangeToken
        guard let primary = Self.validatedInstanceURL(url) else {
            return fail("请输入有效的实例地址（HTTP/HTTPS，不含账号密码、查询、锚点或路径穿越）。")
        }
        guard !replacementAPIKey.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return fail("API 密钥不能包含换行或控制字符。")
        }
        let newKey = replacementAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpointChanged = primary != old.baseURL
        if old.backend == .gateway && endpointChanged && newKey.isEmpty {
            return fail("网关地址变化时必须重新输入访问密钥，以免将旧密钥发送到新服务器。")
        }
        var edited = old
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        edited.name = trimmedName.isEmpty ? primary : trimmedName
        edited.baseURL = primary
        if old.backend == .gateway {
            if !newKey.isEmpty { edited.apiKey = newKey }
            guard !edited.apiKey.isEmpty || (!endpointChanged && newKey.isEmpty) else {
                return fail("网关实例必须配置访问密钥。")
            }
            let dataPath = gatewayDataPath.trimmingCharacters(in: .whitespacesAndNewlines)
            edited.gatewayDataPath = dataPath.isEmpty ? old.gatewayDataPath
                : (dataPath.hasPrefix("/") ? dataPath : "/" + dataPath)
        }
        if edited == old {
            errorText = nil
            return .success
        }
        let keyChanged = edited.apiKey != old.apiKey
        if endpointChanged || keyChanged {
            do {
                _ = try await SessionRefreshLoader.load(
                    api: Self.makeBackend(for: edited), policy: sessionRefreshPolicy)
            } catch {
                guard !Task.isCancelled else { return .failure("编辑已取消。") }
                return fail(
                    "新连接验证失败，原配置及本地数据已保留：" +
                    HermesErrorPresentation.userMessage(for: error))
            }
        }
        guard !Task.isCancelled, activeChangeToken == token,
              instances == initial, instances.indices.contains(index),
              instances[index].id == id else {
            return .failure("实例已发生变化，请重新打开编辑页。")
        }
        var updated = initial
        updated[index] = edited
        let warning: String?
        do { warning = try InstanceStore.save(updated, credentials: credentialStorage) }
        catch {
            return fail(
                "无法安全保存实例，原配置未更改：" +
                HermesErrorPresentation.userMessage(for: error))
        }
        let wasActive = activeIndex == index
        if endpointChanged || keyChanged || edited.gatewayDataPath != old.gatewayDataPath {
            #if canImport(UIKit)
            conversationRuntimes.retireScope(instanceID:
                ChatHistoryIdentity.instanceID(id: old.id, baseURL: old.baseURL))
            #endif
        }
        instances = updated
        credentialWarning = InstanceStore.loadResult(credentials: credentialStorage).warning ?? warning
        if wasActive {
            if keyChanged && !endpointChanged {
                retireHistoryAccount()
                scopeRefreshTask = Task { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    await self.refresh()
                }
            } else if endpointChanged || edited.gatewayDataPath != old.gatewayDataPath {
                switchTo(index, snapshotDeparting: false)
            }
        } else if keyChanged && !endpointChanged {
            let instance = ChatHistoryIdentity.instanceID(id: id, baseURL: primary)
            let account = ChatHistoryIdentity.rotate(instanceID: instance)
            GatewayRunStore.removeAll(instanceID: instance, accountScope: account)
            let scope = instance + "|" + account
            ImageRatioStore.shared.remove(scope: scope)
            ChatAttachmentPlaceholderStore.shared.removeScope(scope)
            RecentModelStore.shared.remove(scope: scope)
            sessionRefreshClock.remove(scope: scope)
            forgetSessionList(scope: scope)
            recordCleanupResult(ChatDraftStore.removeAll(
                instanceID: instance, accountScope: account))
            ChatReadingPositionStore.removeAll(instanceID: instance, accountScope: account)
            ChatReaderPositionStore.removeAll(instanceID: instance, accountScope: account)
            ChatCellStateStore.removeAll(instanceID: instance, accountScope: account)
            SessionTaskStore.remove(instanceID: instance, accountScope: account)
            removeTaskAcknowledgements(instanceID: instance, accountScope: account)
            trackCleanup(Task { [weak self] in
                let report = await ChatHistoryStore.remove(instanceID: instance, accountScope: account)
                self?.recordHistoryCleanupResult(report)
            })
        }
        errorText = warning
        return .success
    }

    static func validatedInstanceURL(_ raw: String) -> String? {
        var u = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while u.hasSuffix("/") { u.removeLast() }
        guard let c = URLComponents(string: u),
              let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = c.host, !host.isEmpty,
              c.user == nil, c.password == nil,
              c.query == nil, c.fragment == nil,
              !c.path.split(separator: "/", omittingEmptySubsequences: true).contains("..") else {
            return nil
        }
        return normalizedBaseURL(u)
    }

    var canDeleteInstance: Bool { instances.count > 1 }

    func deleteInstance(at offsets: IndexSet) {
        guard canDeleteInstance else {
            errorText = "至少保留一个实例"
            return
        }
        let validOffsets = IndexSet(offsets.filter { instances.indices.contains($0) })
        guard !validOffsets.isEmpty else { return }
        var updated = instances
        updated.remove(atOffsets: validOffsets)
        guard !updated.isEmpty else { errorText = "至少保留一个实例"; return }
        let warning: String?
        do { warning = try InstanceStore.save(updated, credentials: credentialStorage) }
        catch {
            errorText = "无法移除实例：\(HermesErrorPresentation.userMessage(for: error))"
            return
        }
        let oldID = active.id
        let activeWasDeleted = validOffsets.contains(activeIndex)
        if !activeWasDeleted && hasLoadedSessions {
            rememberSessionList(sessions, scope: sessionListScopeKey)
        }
        #if canImport(UIKit)
        if !activeWasDeleted {
            conversationRuntimes.detachScope(instanceID: historyInstanceID,
                accountScope: historyAccountScope)
        }
        #endif
        for index in validOffsets {
            let item = instances[index]
            let instance = ChatHistoryIdentity.instanceID(id: item.id, baseURL: item.baseURL)
            #if canImport(UIKit)
            conversationRuntimes.retireScope(instanceID: instance)
            #endif
            let previous = ChatHistoryIdentity.rotate(instanceID: instance)
            GatewayRunStore.removeAll(instanceID: instance)
            ImageRatioStore.shared.remove(scope: instance + "|" + previous)
            ChatAttachmentPlaceholderStore.shared.removeScope(instance + "|" + previous)
            RecentModelStore.shared.remove(scope: instance + "|" + previous)
            sessionRefreshClock.remove(scope: instance + "|" + previous)
            forgetSessionList(scope: instance + "|" + previous)
            recordCleanupResult(ChatDraftStore.removeAll(
                instanceID: instance, accountScope: previous))
            ChatReadingPositionStore.removeAll(instanceID: instance, accountScope: previous)
            ChatReaderPositionStore.removeAll(instanceID: instance, accountScope: previous)
            ChatCellStateStore.removeAll(instanceID: instance, accountScope: previous)
            SessionTaskStore.remove(instanceID: instance, accountScope: previous)
            removeTaskAcknowledgements(instanceID: instance, accountScope: previous)
            trackCleanup(Task { [weak self] in
            let result = await ChatHistoryStore.remove(instanceID: instance, accountScope: previous)
            self?.recordHistoryCleanupResult(result)
        })
        }
        instances = updated
        let next = instances.firstIndex { $0.id == oldID } ?? 0
        switchTo(next, snapshotDeparting: false)
        errorText = warning
        credentialWarning = InstanceStore.loadResult(credentials: credentialStorage).warning ?? warning
    }

    var needsInstanceSetup: Bool {
        active.backend != .gateway || Self.normalizedBaseURL(active.baseURL) == nil
            || active.baseURL == HermesInstance.invalidPlaceholderBaseURL
    }

    func refresh() async {
        if needsInstanceSetup {
            loadingSessions = false
            if errorText == nil { errorText = credentialWarning ?? Self.unconfiguredInstanceMessage }
            return
        }
        if active.backend == .gateway, active.apiKey.isEmpty, credentialWarning != nil {
            let loaded = InstanceStore.loadResult(credentials: credentialStorage)
            credentialWarning = loaded.warning
            guard let restored = loaded.instances.first(where: { $0.id == active.id }),
                  !restored.apiKey.isEmpty else {
                credentialWarning = loaded.warning ?? "暂时无法读取网关密钥，请解锁设备后下拉刷新重试。"
                errorText = credentialWarning
                return
            }
            instances[activeIndex].apiKey = restored.apiKey
            api = Self.makeBackend(for: active)
        }
        if active.backend == .gateway, active.apiKey.isEmpty {
            loadingSessions = false
            let message = Self.missingAPIKeyMessage
            if errorText != message { errorText = message }
            return
        }
        ImageRatioStore.shared.preload(scope: historyInstanceID + "|" + historyAccountScope)
        RuntimeLogRecorder.shared.configureAppScope(
            instanceID: historyInstanceID, accountScope: historyAccountScope)
        if let refreshTask { await refreshTask.value; return }
        let scope = actionScope
        let requestAPI = api
        let generation = UUID()
        refreshGeneration = generation
        loadingSessions = true
        errorText = nil
        let task = Task { [weak self] in
            guard let self else { return }
            await self.fetchSessions(api: requestAPI, scope: scope, generation: generation)
        }
        refreshTask = task
        await task.value
        if refreshGeneration == generation { refreshTask = nil }
    }

    private func invalidateListRefresh() {
        refreshGeneration = UUID()
        refreshTask?.cancel()
        refreshTask = nil
    }

    private func fetchSessions(api requestAPI: GatewayBackend, scope: ActionScope, generation: UUID) async {
        defer { if refreshGeneration == generation, isCurrent(scope) { loadingSessions = false } }
        do {
            guard isCurrent(scope), refreshGeneration == generation, !Task.isCancelled else { return }
            let rows = try await SessionRefreshLoader.load(
                api: requestAPI, policy: sessionRefreshPolicy)
            guard isCurrent(scope), refreshGeneration == generation, !Task.isCancelled else { return }
            RuntimeLogRecorder.shared.recordApp(.info, "sessions", "ok count=\(rows.count)")
            needsLogin = false
            let next = rows.filter { $0.archived != true }
                .sorted { ($0.updatedDate ?? .distantPast) > ($1.updatedDate ?? .distantPast) }
            markCompletions(previous: sessions, next: next)
            let live = Set(next.map(\.sessionId))
            if !completedSessionIDs.isSubset(of: live) {
                completedSessionIDs.formIntersection(live)
                persistCompletions()
            }
            let prunedTasks = SessionTaskCenter.prune(
                observations: sessionTaskObservations,
                liveSessionIDs: live
            )
            if prunedTasks != sessionTaskObservations {
                sessionTaskObservations = prunedTasks
                persistSessionTaskObservations(
                    prunedTasks,
                    instanceID: historyInstanceID,
                    accountScope: historyAccountScope
                )
            }
            let outstanding = CreatedSessionRecoveryStore.reconcile(
                authoritative: Set(next.map(\.sessionId)),
                instanceID: historyInstanceID, accountScope: historyAccountScope)
            let visible = next + outstanding.map { SessionSummary.placeholder(id: $0) }
            if sessions != visible { sessions = visible }
            hasLoadedSessions = true
            rememberSessionList(visible, scope: sessionListScopeKey)
            let refreshedAt = Date()
            sessionRefreshClock.recordSuccess(
                scope: historyInstanceID + "|" + historyAccountScope,
                at: refreshedAt)
            lastSessionRefresh = refreshedAt
            scheduleUnopenedSessionRecovery()
        } catch is SessionRefreshTimeout {
            guard isCurrent(scope), refreshGeneration == generation, !Task.isCancelled else { return }
            errorText = sessions.isEmpty
                ? "请求超过时限，当前没有可保留的会话；下拉重试。"
                : "请求超过时限；列表仍显示上次成功刷新的内容。"
            RuntimeLogRecorder.shared.recordApp(.error, "sessions", "timeout")
        } catch {
            guard isCurrent(scope), refreshGeneration == generation,
                  !Task.isCancelled, !Self.isCancellation(error) else { return }
            errorText = HermesErrorPresentation.userMessage(for: error)
            if case APIError.http(let code, _) = error, code == 401 || code == 403 {
                needsLogin = true
            }
            RuntimeLogRecorder.shared.recordApp(.error, "sessions", "fail err=\(error.localizedDescription)")
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    func updateGatewayAPIKey(_ value: String) async {
        guard active.backend == .gateway, !Task.isCancelled else { return }
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { errorText = "请输入 API 密钥。"; return }
        guard !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            errorText = "API 密钥不能包含换行或控制字符。"
            return
        }
        guard Self.normalizedBaseURL(active.baseURL) != nil else {
            errorText = "实例地址无效，请先修正网关地址。"
            return
        }
        let scope = actionScope
        let originalIndex = activeIndex
        let originalID = active.id
        var probeInstance = active
        probeInstance.apiKey = key
        let probe = Self.makeBackend(for: probeInstance)
        do {
            _ = try await probe.sessions()
            guard isCurrent(scope), !Task.isCancelled,
                  instances.indices.contains(originalIndex),
                  instances[originalIndex].id == originalID else { return }
        } catch {
            guard isCurrent(scope), !Task.isCancelled else { return }
            errorText = "API 密钥验证失败，本地数据已保留。请检查密钥或网关地址后重试。"
            RuntimeLogRecorder.shared.recordApp(.error, "credential", "probe fail err=\(error.localizedDescription)")
            return
        }
        var updated = instances
        updated[originalIndex].apiKey = key
        let warning: String?
        do { warning = try InstanceStore.save(updated, credentials: credentialStorage) }
        catch {
            errorText = "无法安全保存 API 密钥：\(HermesErrorPresentation.userMessage(for: error))"
            return
        }
        instances = updated
        credentialWarning = InstanceStore.loadResult(credentials: credentialStorage).warning ?? warning
        retireHistoryAccount()
        needsLogin = false
        errorText = nil
        let newScope = actionScope
        await refresh()
        if isCurrent(newScope), !Task.isCancelled, errorText == nil { errorText = warning }
    }

    func createSessionForHomeTurn(_ text: String, model option: ModelOption?,
                                  sendImmediately: Bool = true) async -> Bool {
        let eligible = sendImmediately
            ? HomeTurnPolicy.canSubmit(text: text, creating: creating,
                                       needsSetup: needsInstanceSetup)
            : HomeTurnPolicy.canStartAttachment(creating: creating,
                                                needsSetup: needsInstanceSetup)
        guard eligible, !clearingHistory, !needsLogin else { return false }
        if let option {
            let count = modelCatalog?.options.filter { $0.model == option.model }.count ?? 0
            guard HomeTurnPolicy.modelIsUnambiguous(option.model, matchingCount: count) else {
                homeSendError = "同名模型无法区分 provider；请先新建会话，再选择模型。"
                return false
            }
        }
        let scope = actionScope
        let requestAPI = api
        let instanceID = historyInstanceID
        let accountScope = historyAccountScope
        let generation = UUID()
        createGeneration = generation
        creating = true
        homeSendError = nil
        defer { if createGeneration == generation { creating = false } }
        var createdSID: String?
        do {
            let sid = try await requestAPI.createSession(
                title: nil, model: option?.model)
            createdSID = sid
            guard isCurrent(scope), createGeneration == generation,
                  !Task.isCancelled else {
                retainKnownCreatedSession(sid, instanceID: instanceID,
                                          accountScope: accountScope)
                return false
            }
            let store = ChatDraftStore(instanceID: instanceID, accountScope: accountScope,
                sessionID: sid, legacyBaseURL: requestAPI.gatewayBaseURL.absoluteString,
                fileStore: LocalDataFileStore(instanceID: instanceID,
                    accountScope: accountScope, sessionID: sid))
            let saved = store.save(text)
            guard saved.succeeded else {
                retainKnownCreatedSession(sid, instanceID: instanceID,
                                          accountScope: accountScope)
                homeSendError = "会话已创建，但草稿保存失败，消息未发送。请保留输入内容，并在会话列表查看新会话。"
                return false
            }
            if sendImmediately {
                homeAttachmentIntent = nil
                homeTurnClaim.arm(.init(instanceID: instanceID, accountScope: accountScope,
                                        sessionID: sid, text: text))
            } else {
                homeTurnClaim.cancel()
                homeAttachmentIntent = .init(id: UUID(), instanceID: instanceID,
                    accountScope: accountScope, sessionID: sid)
            }
            if !sessions.contains(where: { $0.sessionId == sid }) {
                sessions.insert(.placeholder(id: sid), at: 0)
            }
            currentSessionID = sid
            return true
        } catch {
            if let createdSID {
                retainKnownCreatedSession(createdSID, instanceID: instanceID,
                                          accountScope: accountScope)
            }
            guard isCurrent(scope), createGeneration == generation else { return false }
            let message = HermesErrorPresentation.userMessage(for: error)
            homeSendError = createdSID == nil
                ? "暂时无法确认会话是否已创建。请先刷新会话列表，不要重复创建：\(message)"
                : "会话已创建，但后续处理未完成，原消息未发送。请查看会话列表：\(message)"
            return false
        }
    }

    func consumeHomeTurn(for sessionID: String) -> String? {
        guard currentSessionID == sessionID else { return nil }
        return homeTurnClaim.claim(instanceID: historyInstanceID,
                                  accountScope: historyAccountScope, sessionID: sessionID)
    }

    func consumeHomeAttachmentRequest(for sessionID: String) -> Bool {
        guard currentSessionID == sessionID,
              let intent = homeAttachmentIntent,
              intent.owns(instanceID: historyInstanceID, accountScope: historyAccountScope,
                          sessionID: sessionID) else { return false }
        homeAttachmentIntent = nil
        return true
    }

    func acknowledgeHomeAttachmentIntent(_ id: UUID) {
        guard homeAttachmentIntent?.id == id else { return }
        homeAttachmentIntent = nil
    }

    func createSession() async {
        guard !creating, !clearingHistory, !needsLogin else { return }
        homeTurnClaim.cancel()
        homeAttachmentIntent = nil
        let scope = actionScope
        let instanceID = historyInstanceID
        let accountScope = historyAccountScope
        let requestAPI = api
        let generation = UUID()
        createGeneration = generation
        creating = true
        defer { if createGeneration == generation { creating = false } }
        do {
            let sid = try await requestAPI.createSession(title: nil, model: nil)
            guard isCurrent(scope), createGeneration == generation else {
                retainKnownCreatedSession(sid, instanceID: instanceID,
                                          accountScope: accountScope)
                return
            }
            if !sessions.contains(where: { $0.sessionId == sid }) {
                sessions.insert(.placeholder(id: sid), at: 0)
            }
            currentSessionID = sid
        } catch {
            guard isCurrent(scope), createGeneration == generation else { return }
            errorText = "暂时无法确认会话是否已创建，请先刷新会话列表：" +
                HermesErrorPresentation.userMessage(for: error)
        }
    }
}

@MainActor
struct DormantRuntimeAdmission {
    struct Key: Hashable {
        let instanceID: String
        let accountScope: String
        let sessionID: String
    }
    struct Candidate {
        let key: Key
        let observation: SessionTaskObservation
        let api: GatewayBackend
    }
    private var attempted: [Key: TimeInterval] = [:]
    private var admissionOrder: [Key: TimeInterval] = [:]

    static func recoverySignal(for observation: SessionTaskObservation) -> SessionTaskSignal? {
        if observation.signals.contains(.needsVerification) { return .needsVerification }
        if observation.signals.contains(.recoveryTracked) { return .recoveryTracked }
        if observation.signals.contains(.running) { return .running }
        return nil
    }

    static func eligibleKeys(_ keys: [Key], attempted: [Key: TimeInterval],
                             now: TimeInterval, cooldown: TimeInterval = 30,
                             limit: Int = 5, admissionOrder: [Key: TimeInterval] = [:]) -> [Key] {
        keys.filter { key in
            attempted[key].map { now - $0 >= cooldown } ?? true
        }.sorted { lhs, rhs in
            let l = max(attempted[lhs] ?? -.infinity, admissionOrder[lhs] ?? -.infinity)
            let r = max(attempted[rhs] ?? -.infinity, admissionOrder[rhs] ?? -.infinity)
            if l != r { return l < r }
            if lhs.instanceID != rhs.instanceID { return lhs.instanceID < rhs.instanceID }
            if lhs.accountScope != rhs.accountScope { return lhs.accountScope < rhs.accountScope }
            return lhs.sessionID < rhs.sessionID
        }.prefix(max(0, limit)).map { $0 }
    }

    mutating func schedule(candidates: [Candidate], limit: Int = 5,
                  now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                  isEligible: (Key, SessionTaskSignal, Double) -> Bool,
                  onRestore: (Candidate) -> Bool) {
        let indexed = Dictionary(candidates.map { ($0.key, $0) },
                                 uniquingKeysWith: { first, _ in first })
        guard limit > 0 else { return }
        attempted = attempted.filter { now - $0.value < 3600 }
        admissionOrder = admissionOrder.filter { now - $0.value < 3600 }
        var admissionAttempts = 0
        for key in Self.eligibleKeys(Array(indexed.keys), attempted: attempted, now: now,
                                     limit: indexed.count, admissionOrder: admissionOrder) {
            guard admissionAttempts < limit else { break }
            guard let candidate = indexed[key],
                  let signal = Self.recoverySignal(for: candidate.observation),
                  isEligible(key, signal, candidate.observation.version(for: signal)) else { continue }
            admissionAttempts += 1
            admissionOrder[key] = now
            if onRestore(candidate) { attempted[key] = now }
        }
    }
}

extension ModelCatalogError: HermesErrorPresentationProviding {
    var userFacingMessage: String {
        switch self {
        case .malformed:
            return "模型目录格式无法识别"
        case .server(let detail):
            return HermesErrorPresentation.sanitizedServerMessage(detail)
        }
    }

    var diagnosticCategory: String {
        switch self {
        case .malformed: return "model-catalog:malformed"
        case .server: return "model-catalog:server"
        }
    }
}
