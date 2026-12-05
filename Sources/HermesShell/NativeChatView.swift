import Combine
import SwiftUI
import UIKit

@MainActor final class ChatSessionObjects: ObservableObject {
    struct Runtime {
        let model: NativeChatModel
        let timeline: ChatTimelineProjection
    }

    let runtimeKey: ConversationRuntimeRegistry.Key
    let presentation: UUID
    let registry: ConversationRuntimeRegistry
    let queueEditor = QueueEditorPresentationState()
    let draftStore: ChatDraftStore
    let imageRatios: ImageRatioSnapshot
    let gateway: GatewayBackend
    let initialReadingPosition: ChatReadingPosition?
    @Published private(set) var runtime: Runtime?
    @Published private(set) var initialDraft = ""
    @Published private(set) var draftChanges = Empty<String, Never>().eraseToAnyPublisher()
    private var subscriptions: Set<AnyCancellable> = []
    private let sessionID: String
    private let api: GatewayBackend
    private let instanceID: String
    private let accountScope: String
    private let historyStore: ChatHistoryStore

    init(sessionID: String, api: GatewayBackend, instanceID: String, accountScope: String, readingStore: ChatReadingPositionStore, historyStore: ChatHistoryStore, registry: ConversationRuntimeRegistry) {
        self.registry = registry
        self.gateway = api
        self.sessionID = sessionID
        self.api = api
        self.instanceID = instanceID
        self.accountScope = accountScope
        self.historyStore = historyStore
        let lease = UUID()
        self.presentation = lease
        let key = ConversationRuntimeRegistry.Key(instanceID: instanceID, accountScope: accountScope, sessionID: sessionID)
        self.runtimeKey = key
        let scope = instanceID + "|" + accountScope
        let storage = SessionStorageBundle(instanceID: instanceID, accountScope: accountScope, sessionID: sessionID, legacyBaseURL: api.gatewayBaseURL.absoluteString)
        self.draftStore = storage.draftStore
        self.imageRatios = ImageRatioStore.shared.snapshot(scope: scope, sessionID: sessionID)
        self.initialReadingPosition = readingStore.load()
    }

    @discardableResult
    func attachRuntimeIfNeeded() -> Runtime? {
        if let runtime { return runtime }
        let scope = instanceID + "|" + accountScope
        let model = registry.claim(runtimeKey, presentation: presentation) {
            NativeChatModel(sessionID: sessionID, api: api, draftStore: draftStore,
                historyStore: historyStore, displayScope: scope,
                makeDraftStoreForSession: { targetSessionID in
                    SessionStorageBundle(
                        instanceID: self.instanceID,
                        accountScope: self.accountScope,
                        sessionID: targetSessionID,
                        legacyBaseURL: self.api.gatewayBaseURL.absoluteString
                    ).draftStore
                })
        }
        let timeline = ChatTimelineProjection(model: model)
        initialDraft = model.draftRecoveryUnreadable ? "" : draftStore.load()
        draftChanges = model.$draft.prepend(model.draft).eraseToAnyPublisher()
        bindUIChanges(to: model, timeline: timeline)
        let next = Runtime(model: model, timeline: timeline)
        runtime = next
        return next
    }

    private func bindUIChanges(to model: NativeChatModel,
                               timeline: ChatTimelineProjection) {
        let changes: [AnyPublisher<Void, Never>] = [
            model.$transcript.map(\.usage).removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            model.$streamActivity.map { _ in () }.eraseToAnyPublisher(),
            model.$authenticationRequired.map { _ in () }.eraseToAnyPublisher(),
            model.$completedReplies.map { _ in () }.eraseToAnyPublisher(),
            model.$readOnly.map { _ in () }.eraseToAnyPublisher(),
            model.$observedRun.map { _ in () }.eraseToAnyPublisher(),
            model.$suspended.map { _ in () }.eraseToAnyPublisher(),
            model.$reconciling.map { _ in () }.eraseToAnyPublisher(),
            model.historyReadActivityChanges,
            model.$olderOffset.map { _ in () }.eraseToAnyPublisher(),
            model.$olderLimitReached.map { _ in () }.eraseToAnyPublisher(),
            model.$error.map { _ in () }.eraseToAnyPublisher(),
            model.$notice.map { _ in () }.eraseToAnyPublisher(),
            model.$pendingAbsent.map { _ in () }.eraseToAnyPublisher(),
            model.$incompletePendingControlsRunID.map { _ in () }.eraseToAnyPublisher(),
            model.$pendingApprovals.map { _ in () }.eraseToAnyPublisher(),
            model.$approving.map { _ in () }.eraseToAnyPublisher(),
            model.$pendingClarifies.map { _ in () }.eraseToAnyPublisher(),
            model.$clarifying.map { _ in () }.eraseToAnyPublisher(),
            model.$settledAttachmentPaths.map { _ in () }.eraseToAnyPublisher(),
            model.$draftRecoveryUnreadable.map { _ in () }.eraseToAnyPublisher(),
            model.$streamID.map { _ in () }.eraseToAnyPublisher(),
            model.$sessionModel.map { _ in () }.eraseToAnyPublisher(),
            model.$sessionProvider.map { _ in () }.eraseToAnyPublisher(),
            model.$requestedReasoningEffort.map { _ in () }.eraseToAnyPublisher(),
            model.$reasoning.map { _ in () }.eraseToAnyPublisher(),
            model.$sendMode.map { _ in () }.eraseToAnyPublisher(),
            model.$messageOutbox.map { _ in () }.eraseToAnyPublisher(),
            model.$latestAdmittedMessageID.map { _ in () }.eraseToAnyPublisher(),
            model.$localRecordIssues.map { _ in () }.eraseToAnyPublisher(),
            model.$sendingWhileRunning.map { _ in () }.eraseToAnyPublisher(),
            model.$pendingRecoveryUnreadable.map { _ in () }.eraseToAnyPublisher(),
            model.$queueRecoveryUnreadable.map { _ in () }.eraseToAnyPublisher(),
            model.$settledLocalAttachmentIDs.map { _ in () }.eraseToAnyPublisher()
        ]
        Publishers.Merge(
            Publishers.MergeMany(changes),
            timeline.objectWillChange.map { _ in () }.eraseToAnyPublisher()
        )
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &subscriptions)
    }
}

struct NativeChatView: View {
    let sessionID: String
    let title: String
    let onOpenSidebar: () -> Void
    let readingStore: ChatReadingPositionStore
    var imageRatios: ImageRatioSnapshot { objects.imageRatios }
    var initialReadingPosition: ChatReadingPosition? { objects.initialReadingPosition }
    @State var restoringReading = false
    @State var restoreCancelled = false
    @State private var foregroundResumeTask: Task<Void, Never>?
    @State private var foregroundResumeTicket = UUID()
    @State var showFind = false
    @State var findQuery = ""
    @State var findHits: [ChatConversationSearch.Hit] = []
    @State var findHasMoreMatches = false
    @State var findQueryTooLong = false
    @State var findOrigin: ChatReadingPosition?
    @State var findIndex = 0
    @State var finding = false
    @State var findTask: Task<Void, Never>?
    @State var findWork = FindWorkState()
    @State var findWorker = ChatFindWorker()
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @StateObject var objects: ChatSessionObjects
    var draftStore: ChatDraftStore { objects.draftStore }
    @State var draftSync = ChatComposerDraftSync()
    @State var clarifyTextModes: Set<String> = []
    @State var clarifyDrafts: [String: String] = [:]
    @State var clarifySelections: [String: Set<Int>] = [:]
    @State var expandedRequestID: String?
    @State var composerInsertion = ChatComposerInsertion()
    @State var syncedDraft = ""
    @StateObject var attachments: AttachmentComposerModel
    @State var preparingAttachmentSend = false
    @State var scroll = ChatScrollState()
    @State var cellStates: [String: ChatCellState] = [:]
    @State var scrollCommand = ChatScrollCommand()
    @State var pendingUserTurnFocus = false
    @State var userIDBeforeSend: String?
    @State var focusedUserTurnID: String?
    @State var focusedUserTurnProof: ChatTurnFocusProof?
    @State var isLoadingOlder = false
    @State var paginationOwnership = ChatPaginationOwnership()
    @State var paginationTask: Task<Void, Never>?
    @State var toast: String?
    @State var toastTask: Task<Void, Never>?
    @State var visible = false
    @State var attachmentPickerTrigger = 0
    @State var pendingHomeAttachmentIntent: HomeAttachmentIntent?
    @State var attachmentTarget: String?
    @State var attachmentHighlight: String?
    @State var attachmentHighlightTask: Task<Void, Never>?
    @StateObject var navigation = ChatNavigationModel()
    @State private var readerPositionStore: ChatReaderPositionStore
    @State var showRename = false
    @State var renameDraft = ""
    @StateObject var export = ChatExportController()
    @State var composerFocused = false
    @State var resumeHint: ReadingResumeSummary?
    @State var resumePosition: ChatReadingPosition?
    @State var controllerBox = WeakScrollController()
    let displayScope: String
    @EnvironmentObject var app: AppState
    @Environment(\.scenePhase) var scenePhase
    @Environment(\.dismiss) var dismiss
    @Environment(\.dynamicTypeSize) var dynamicTypeSize
    @Environment(\.colorScheme) var colorScheme

    init(sessionID: String, title: String, api: GatewayBackend, instanceID: String, accountScope: String, readingStore: ChatReadingPositionStore, historyStore: ChatHistoryStore, registry: ConversationRuntimeRegistry, onOpenSidebar: @escaping () -> Void = {}) {
        self.sessionID = sessionID
        self.title = title
        self.onOpenSidebar = onOpenSidebar
        self.displayScope = instanceID + "|" + accountScope
        self.readingStore = readingStore
        _readerPositionStore = State(initialValue: ChatReaderPositionStore(instanceID: instanceID, accountScope: accountScope, sessionID: sessionID))
        _attachments = StateObject(
            wrappedValue: AttachmentComposerModel(
                api: api, sessionID: sessionID,
                draftStore: ChatDraftStore(instanceID: instanceID, accountScope: accountScope, sessionID: sessionID, legacyBaseURL: api.gatewayBaseURL.absoluteString, fileStore: LocalDataFileStore(instanceID: instanceID, accountScope: accountScope, sessionID: sessionID))))
        _objects = StateObject(wrappedValue: ChatSessionObjects(sessionID: sessionID, api: api, instanceID: instanceID, accountScope: accountScope, readingStore: readingStore, historyStore: historyStore, registry: registry))
    }

    var model: NativeChatModel {
        guard let model = objects.runtime?.model else {
            preconditionFailure("NativeChatView accessed its runtime before presentation attachment")
        }
        return model
    }
    var timeline: ChatTimelineProjection {
        guard let timeline = objects.runtime?.timeline else {
            preconditionFailure("NativeChatView accessed its timeline before presentation attachment")
        }
        return timeline
    }

    var items: [ChatRowItem] { timeline.items }

    var modelLabel: String {
        let current = model.sessionModel ?? app.currentSession?.model
        if let option = app.modelCatalog?.option(matching: current, provider: model.sessionProvider) { return option.label }
        return current?.isEmpty == false ? current! : "默认模型"
    }

    private struct HomeAttachmentReadiness: Equatable {
        let intent: HomeAttachmentIntent?
        let panelPresented: Bool
        let renaming: Bool
        let canAccept: Bool
        let preparing: Bool
        let draftUnreadable: Bool
        let importing: Bool
    }

    private var homeAttachmentReadiness: HomeAttachmentReadiness {
        HomeAttachmentReadiness(
            intent: app.homeAttachmentIntent, panelPresented: navigation.panel != nil, renaming: showRename, canAccept: model.canAcceptMessage, preparing: preparingAttachmentSend, draftUnreadable: model.draftRecoveryUnreadable, importing: attachments.isImporting)
    }

    private func isCurrentPresentation(_ app: AppState, instance: UUID,
                                       account: String, change: Int) -> Bool {
        visible && app.active.id == instance && app.historyAccountScope == account &&
            app.activeChangeToken == change && app.currentSessionID == sessionID
    }

    private func cancelForegroundResume() {
        foregroundResumeTask?.cancel()
        foregroundResumeTask = nil
    }

    private func recordTaskSignals() {
        guard objects.registry.owns(objects.runtimeKey, presentation: objects.presentation) else { return }
        app.recordRuntimeSignals(model, key: objects.runtimeKey)
    }

    private var layoutContent: some View {
        VStack(spacing: 0) {
            header
            findBar
            readingPositionBar
            thread
            pendingRequestsSection
            composerSection
        }.background(AppTheme.canvas).overlay(alignment: .top) { toastView }.sheet(item: navigation.binding, onDismiss: panelDidDismiss) { panel in panelContent(panel).presentationDragIndicator(.visible).presentationCornerRadius(AppTheme.radiusSheet) }.alert(
            "重命名会话", isPresented: $showRename
        ) {
            TextField("会话标题", text: $renameDraft)
            Button("取消", role: .cancel) {}
            Button("保存") {
                let value = renameDraft
                Task {
                    await app.rename(sessionID: sessionID, title: value)
                    if let failure = app.sessionActionError { showToast("改名失败：\(failure)") }
                }
            }
        } message: {
            Text("只改显示标题，不影响会话内容。")
        }.overlay(alignment: .top) { exportOverlay }.onChange(of: export.sharingFile?.id) { _, _ in if let file = export.sharingFile { showPanel(.share(file)) } }
    }

    private var lifecycleContent: some View {
        layoutContent.task { [app] in
            guard objects.registry.reattach(objects.runtimeKey, presentation: objects.presentation, model: model) else { return }
            app.bindRuntime(model, key: objects.runtimeKey)
            guard displayScope == app.historyInstanceID + "|" + app.historyAccountScope, app.currentSessionID == sessionID else { return }
            visible = true
            syncedDraft = objects.initialDraft
            let registry = objects.registry
            let key = objects.runtimeKey
            let lease = objects.presentation
            attachments.mayPersistDraft = { registry.owns(key, presentation: lease) }
            attachments.consumeAdmittedIDs(Set(model.settledLocalAttachmentIDs))
            attachments.consumeSettledPaths(Set(model.settledAttachmentPaths))
            model.settledAttachmentPaths = []
            let instance = app.active.id
            let account = app.historyAccountScope
            let changeToken = app.activeChangeToken
            model.onAuthenticationRequired = { [weak app] in
                guard let app, app.active.id == instance, app.historyAccountScope == account, app.activeChangeToken == changeToken else { return }
                app.needsLogin = true
            }
            model.onApprovalArrived = { [weak app] sessionID, requestID in
                guard let app, app.active.id == instance, app.historyAccountScope == account, app.activeChangeToken == changeToken else { return }
                app.approvalArrived(sessionID: sessionID, requestID: requestID)
            }
            model.onApprovalResolved = { [weak app] sessionID, requestID in
                guard let app, app.active.id == instance, app.historyAccountScope == account, app.activeChangeToken == changeToken else { return }
                app.approvalResolved(sessionID: sessionID, requestID: requestID)
            }
            model.onClarifyArrived = { [weak app] sessionID, requestID in
                guard let app, app.active.id == instance, app.historyAccountScope == account, app.activeChangeToken == changeToken else { return }
                app.clarifyArrived(sessionID: sessionID, requestID: requestID)
            }
            model.onClarifyResolved = { [weak app] sessionID, requestID in
                guard let app, app.active.id == instance, app.historyAccountScope == account, app.activeChangeToken == changeToken else { return }
                app.clarifyResolved(sessionID: sessionID, requestID: requestID)
            }
            model.onWritableSessionFork = { [weak app] forkID in
                guard let app,
                      app.active.id == instance,
                      app.historyAccountScope == account,
                      app.activeChangeToken == changeToken else { return }
                if app.openWritableFork(from: sessionID, id: forkID) {
                    app.resumeQueueAfterOpeningSession(forkID)
                }
            }
            let warmupSample = ChatPerformanceRecorder.shared.begin()
            await model.warmupCachedHistory()
            ChatPerformanceRecorder.shared.finish(.historyWarmup, warmupSample)
            guard !Task.isCancelled, isCurrentPresentation(app, instance: instance, account: account, change: changeToken) else { return }
            restoreCollapsedCells()
            if model.cachedHistoryDate != nil {
                prepareResumeHint()
                if let position = initialReadingPosition, !position.following, items.contains(where: { $0.id == position.rowID }) { await restoreReadingPosition(position) }
            }
            guard !Task.isCancelled, isCurrentPresentation(app, instance: instance, account: account, change: changeToken) else { return }
            if let firstText = app.consumeHomeTurn(for: sessionID) {
                if model.canAcceptMessage && model.draft == firstText {
                    syncedDraft = firstText
                    userIDBeforeSend = model.latestSubmissionFocus?.localID
                    pendingUserTurnFocus = true
                    let accepted = await model.acceptMessage()
                    if !accepted { pendingUserTurnFocus = false }
                } else {
                    pendingUserTurnFocus = false
                    model.notice = "新会话已创建，首条消息仍在草稿中。请打开草稿继续。"
                }
            }
            guard !Task.isCancelled, isCurrentPresentation(app, instance: instance, account: account, change: changeToken) else { return }
            if model.suspended { await model.resumeForeground() } else { await model.load(silent: !model.transcript.messages.isEmpty, preserveLoadedOlder: true) }
            model.scheduleAutomaticReconciliation()
            presentHomeAttachmentIntentIfReady()
            guard !Task.isCancelled, isCurrentPresentation(app, instance: instance, account: account, change: changeToken) else { return }
            restoreCollapsedCells()
            prepareResumeHint()
            await restoreReadingPosition()
            guard !Task.isCancelled, isCurrentPresentation(app, instance: instance, account: account, change: changeToken) else { return }
            if let position = resumePosition, items.contains(where: { $0.id == position.rowID }) { resumeHint = nil }
            if !model.draftRecoveryUnreadable, let plan = app.consumeFork(for: sessionID) {
                let token = draftSync.token &+ 1
                model.draft = plan.text
                syncedDraft = plan.text
                draftSync = ChatComposerDraftSync(token: token, text: plan.text)
                if plan.sendImmediately && model.canAcceptMessage {
                    await model.acceptMessage(attachments: plan.attachmentPaths.map { ChatAttachmentPayload(historyPath: $0) })
                } else if plan.sendImmediately {
                    model.notice = "分支已建立，内容仍在草稿中。请打开草稿继续。"
                } else {
                    composerFocused = true
                }
            }
        }.onAppear { presentHomeAttachmentIntentIfReady() }.onChange(of: homeAttachmentReadiness) { _, _ in presentHomeAttachmentIntentIfReady() }.onDisappear {
            attachments.detachPresentation()
            preparingAttachmentSend = false
            retirePagination()
            cancelAutomaticTurnFocus()
            controllerBox.value?.turnReading.reset()
            recordTaskSignals()
            objects.registry.detach(objects.runtimeKey, presentation: objects.presentation)
            visible = false
            Task { @MainActor [weak app] in app?.wakeUnopenedSessionRecovery() }
            if let intent = pendingHomeAttachmentIntent {
                app.acknowledgeHomeAttachmentIntent(intent.id)
                pendingHomeAttachmentIntent = nil
            }
            navigation.reset()
            attachmentHighlightTask?.cancel()
            attachmentHighlight = nil
            cancelExport()
            toastTask?.cancel()
            scheduleFind(.cancelled, jump: false)
            cancelForegroundResume()
        }
    }

    func presentHomeAttachmentIntentIfReady() {
        guard visible, let intent = app.homeAttachmentIntent, intent.owns(instanceID: app.historyInstanceID, accountScope: app.historyAccountScope, sessionID: sessionID) else { return }
        if HomeAttachmentIntentPolicy.shouldOpen(
            intent, available: objects.registry.owns(objects.runtimeKey, presentation: objects.presentation), presenting: navigation.panel != nil || showRename, readOnly: !model.canAcceptMessage || preparingAttachmentSend, recovering: model.draftRecoveryUnreadable,
            importing: attachments.isImporting)
        {
            pendingHomeAttachmentIntent = intent
            attachmentPickerTrigger &+= 1
        }
    }

    private func receiveModelDraft(_ value: String) {
        guard objects.registry.owns(objects.runtimeKey, presentation: objects.presentation), value != syncedDraft else { return }
        let previous = syncedDraft
        syncedDraft = value
        let onlyIfCurrent = value.isEmpty ? previous : nil
        let nextToken = draftSync.token &+ 1
        draftSync = ChatComposerDraftSync(token: nextToken, text: value, onlyIfCurrent: onlyIfCurrent, onlyIfEmpty: !value.isEmpty)
    }

    private var observationContent: some View {
        lifecycleContent.onReceive(objects.draftChanges) { value in receiveModelDraft(value) }.onChange(of: model.uncertain) { _, value in
            if value { model.scheduleAutomaticReconciliation() }
        }.onChange(of: model.running) { _, running in if !running { model.scheduleAutomaticReconciliation() } }.onChange(of: attachments.errorMessage) { _, value in if let value { showToast(value) } }.onChange(of: attachments.lastPersistenceResult, initial: true) { _, value in
            guard let value, objects.registry.owns(objects.runtimeKey, presentation: objects.presentation) else { return }
            if value.succeeded { model.recordSuccessfulLocalWrite(record: .attachmentDraft) } else { model.recordLocalWrite(value, record: .attachmentDraft) }
        }.onChange(of: findQuery) { _, _ in scheduleFind(.queryChanged, jump: false) }.onChange(of: timeline.itemsStamp) { _, _ in
            if showFind { scheduleFind(.contentChanged, jump: false) }
            if pendingUserTurnFocus, let id = model.latestAdmittedMessageID, let proof = model.latestSubmissionFocus, proof.localID == id, id != userIDBeforeSend, timeline.items.contains(where: { $0.id == "m-\(id)" }) {
                pendingUserTurnFocus = false
                focusedUserTurnID = id
                focusedUserTurnProof = proof
                issueScroll(to: "m-\(id)", focusTurn: true)
            }
        }.onChange(of: model.settledLocalAttachmentIDs) { _, ids in
            guard objects.registry.owns(objects.runtimeKey, presentation: objects.presentation) else { return }
            attachments.consumeAdmittedIDs(Set(ids))
        }.onChange(of: model.settledAttachmentPaths) { _, paths in
            guard objects.registry.owns(objects.runtimeKey, presentation: objects.presentation) else { return }
            attachments.consumeSettledPaths(Set(paths))
        }.onChange(of: cellStates) { _, states in cellStateStore.saveCollapsed(Set(states.filter { $0.value.collapsed }.map { $0.key })) }.onChange(of: model.completedReplies) { _, _ in
            pendingUserTurnFocus = false
            if visible && scenePhase == .active && UIAccessibility.isVoiceOverRunning { UIAccessibility.post(notification: .announcement, argument: "回复已完成") }
        }
    }

    var body: some View {
        Group {
            if objects.runtime == nil {
                ProgressView("正在打开会话…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(AppTheme.canvas)
                    .accessibilityLabel("正在打开会话")
            } else {
                attachedContent
            }
        }.task(id: objects.runtimeKey) {
            objects.attachRuntimeIfNeeded()
        }
    }

    var attachedContent: some View {
        observationContent.onChange(of: app.activeChangeToken) { _, _ in
            retirePagination()
            scheduleFind(.cancelled, jump: false)
            showFind = false
            findOrigin = nil
            findHits = []
            findHasMoreMatches = false
            findQueryTooLong = false
            controllerBox.value?.turnReading.reset()
            cancelAutomaticTurnFocus()
            preparingAttachmentSend = false
            cancelExport()
            cancelForegroundResume()
            RemoteImageLoader.shared.purgeAuthenticated()
        }.onChange(of: app.sessionActionError) { _, error in if let error { showToast(error) } }.onChange(of: model.transcript.transcriptStructureID) { _, _ in
            let proof: ChatTurnFocusProof
            if pendingUserTurnFocus {
                guard let next = model.latestSubmissionFocus, next.localID != userIDBeforeSend else { return }
                proof = next
            } else {
                guard let current = focusedUserTurnProof else { return }
                proof = current
            }
            guard let target = proof.targetID(in: model.transcript.messages, coveredFrom: model.olderOffset), target != focusedUserTurnID else { return }
            pendingUserTurnFocus = false
            focusedUserTurnID = target
            focusedUserTurnProof = proof
            issueScroll(to: "m-\(target)", focusTurn: true)
        }.onChange(of: model.transcript.transcriptRevision) { _, _ in
            guard model.running, model.transcript.messages.last?.role == "assistant" else { return }
            var next = scroll
            if next.receivedAssistantUpdate() { scroll = next }
        }.onChange(of: app.currentSession?.model) { _, newValue in
            guard displayScope == app.historyInstanceID + "|" + app.historyAccountScope, app.currentSessionID == sessionID else { return }
            if let newValue, !newValue.isEmpty { model.sessionModel = newValue }
        }.onReceive(NotificationCenter.default.publisher(for: RecoveryNetworkWakeup.restored)) { _ in
            guard visible, scenePhase == .active else { return }
            model.scheduleAutomaticReconciliation(immediate: true)
        }.onChange(of: scenePhase) { _, phase in
            if phase == .active && visible {
                guard foregroundResumeTask == nil else { return }
                restoreCancelled = false
                let ticket = UUID()
                foregroundResumeTicket = ticket
                foregroundResumeTask = Task {
                    defer { if foregroundResumeTicket == ticket { foregroundResumeTask = nil } }
                    await model.resumeForeground()
                    model.scheduleAutomaticReconciliation(immediate: true)
                    guard !Task.isCancelled, foregroundResumeTicket == ticket, scenePhase == .active, visible, !model.syncing, !model.loading else { return }
                    let position = readingStore.load()
                    guard ReadingRestorePolicy.shouldRestoreAnchor(active: scenePhase == .active, visible: visible, following: scroll.following, cancelled: restoreCancelled) else { return }
                    await restoreReadingPosition(position)
                }
            } else if phase == .background {
                preparingAttachmentSend = false
                cancelExport()
                cancelForegroundResume()
                restoreCancelled = true
            }
        }
    }

    func messageReaderSheet(_ message: ChatMessage) -> some View {
        let reply = ChatTimeline.replyText(endingAt: message.id, messages: model.transcript.messages)
        return ChatMessageReader(
            message: message, replyText: reply, initialPosition: readerPositionStore.position(messageID: message.id, content: reply), onPositionChange: { _ in },
            onPositionPersist: { snapshot in readerPositionStore.save(offset: snapshot.offset, maximumOffset: snapshot.maximumOffset, viewportWidth: snapshot.viewportWidth, messageID: message.id, content: reply) }, makeShareFile: { makeReplyShareFile(endingAt: message.id) })
    }
}

final class WeakScrollController { weak var value: ChatScrollController? }
