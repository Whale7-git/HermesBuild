import SwiftUI

extension NativeChatView {
    var showMessageNavigation: Bool {
        get { navigation.panel?.id == "navigation" }
        nonmutating set {
            if newValue {
                showPanel(.navigation)
            } else if navigation.panel?.id == "navigation" {
                closePanel()
            }
        }
    }

    func showPanel(_ panel: ChatPanel) {
        composerFocused = false
        navigation.show(panel)
    }

    func closePanel() {
        navigation.dismiss()
    }

    func dismissPanel(then action: ChatPanelAction) {
        if let immediate = navigation.dismiss(then: action) {
            performPanelAction(immediate)
        }
    }

    func panelDidDismiss() {
        guard visible else { navigation.reset(); return }
        if let target = attachmentTarget {
            attachmentTarget = nil
            if items.contains(where: { $0.id == target }) {
                composerFocused = false
                attachmentHighlightTask?.cancel()
                attachmentHighlight = target
                navigate(to: target)
                attachmentHighlightTask = Task {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled else { return }
                    attachmentHighlight = nil
                }
            } else { showToast("原消息当前不可定位，请刷新历史后重试") }
        }
        export.sharingFile = nil
        if let action = navigation.panelDidDismiss() {
            performPanelAction(action)
        }
    }

    private func performPanelAction(_ action: ChatPanelAction) {
        switch action {
        case .settings: app.showSettings = true
        case .newSession: Task { await app.createSession() }
        case .select(let session): app.openSession(session)
        case .export(let fullHistory): exportTranscript(fullHistory: fullHistory)
        case .locateTool(let id): locateTaskTool(id)
        case .locateMessage(let id):
            guard items.contains(where: { $0.id == id }) else {
                showToast("消息当前不可定位，请刷新历史后重试")
                return
            }
            if cellStates[id]?.collapsed == true { cellStates[id]?.collapsed = false }
            navigate(to: id)
        case .latestMessage:
            goToLatest(animated: true)
        case .find:
            restoreCancelled = true; restoringReading = false; showFind = true
            scheduleFind(.queryChanged, jump: false)
        }
    }

    func locateTaskTool(_ toolID: String) {
        guard let rowID = ChatTaskToolInspector.rowID(for: toolID, in: items),
              let item = items.first(where: { $0.id == rowID }) else {
            showToast("工具记录不在当前已加载的历史中，请刷新后重试")
            return
        }
        var state = cellStates[rowID] ?? ChatCellState()
        state.collapsed = false
        switch item.row.kind {
        case .tools:
            state.toolsExpanded = true
        case .process:
            state.processExpanded = true
            state.toolsExpanded = true
        default: break
        }
        state.expandedToolIDs.insert(toolID)
        cellStates[rowID] = state
        composerFocused = false
        navigate(to: rowID)
    }

    @ViewBuilder
    func panelContent(_ panel: ChatPanel) -> some View {
        switch panel {
        case .models:
            Group {
                if let catalog = app.modelCatalog {
                    ModelPickerView(
                        catalog: catalog,
                        currentModel: model.sessionModel ?? app.currentSession?.model,
                        currentProvider: model.sessionProvider,
                        busy: app.sessionActionBusy,
                        onPick: { option in
                            guard let option else { return }
                            let token = app.activeChangeToken
                            Task {
                                guard app.activeChangeToken == token,
                                      app.currentSessionID == sessionID else { return }
                                let changed = await app.setModel(option, for: sessionID)
                                guard changed, !Task.isCancelled, app.activeChangeToken == token,
                                      app.currentSessionID == sessionID else { return }
                                model.setConfirmedModel(option.model, provider: option.providerID)
                                if !model.api.supportsReasoningEffort { closePanel() }
                            }
                        },
                        onReload: { await app.loadModels(force: true) },
                        errorMessage: app.sessionActionError,
                        reasoningEffort: model.api.supportsReasoningEffort
                            ? Binding(get: { model.requestedReasoningEffort ?? "" },
                                      set: { model.chooseReasoningEffort($0.isEmpty ? nil : $0) })
                            : nil
                    )
                } else {
                    NavigationStack {
                        ContentUnavailableView {
                            Label("模型目录未就绪", systemImage: "cpu")
                        } description: {
                            Text(app.catalogLoading ? "正在读取…" : "还没读到模型目录，或上次读取失败。")
                        } actions: {
                            Button("重新读取") { Task { await app.loadModels(force: true) } }
                        }
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button("关闭") { closePanel() }
                            }
                        }
                    }
                }
            }
            .task { await app.loadModels() }
        case .usage:
            ContextUsageView(usage: model.transcript.usage, contextStatus: model.transcript.contextStatus)
        case .queue:
            ChatQueueManager(model: model, onNewConversation: { dismissPanel(then: .newSession) },
                             editor: objects.queueEditor)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        case .navigation:
            ChatNavigationView(
                nodes: ChatTimeline.navigationNodes(
                    items: items,
                    messages: model.transcript.messages,
                    limit: 300),
                canLoadOlder: model.olderOffset > 0 && !model.loading && !model.running
                    && !model.reconciling && model.cachedHistoryDate == nil && !model.olderLimitReached,
                onLoadOlder: { await model.loadOlder() },
                onSelect: { id in dismissPanel(then: .locateMessage(id)) },
                onLatest: { dismissPanel(then: .latestMessage) }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        case .reader(let message):
            messageReaderSheet(message)
        case .attachments(let filter):
            AttachmentOverview(model: model, baseURL: objects.gateway.attachmentBaseURL,
                sessionID: sessionID, scope: displayScope,
                authorization: objects.gateway.attachmentPreviewAuthorization,
                ratios: imageRatios, onLocate: { attachmentTarget = $0 }, initialFilter: filter)
        case .share(let file):
            ShareSheet(items: [file.url], lifetime: file.lifetime) { closePanel() }
        case .task:
            ChatTaskPanel(model: model, onQueue: { showPanel(.queue) },
                          onLocateTool: { dismissPanel(then: .locateTool($0)) })
                .presentationDetents([.medium, .large])
        case .info:
            ChatConversationInfo(model: model, title: currentTitle, instance: app.active.name,
                modelLabel: modelLabel, baseURL: objects.gateway.attachmentBaseURL, sessionID: sessionID,
                scope: displayScope, authorization: objects.gateway.attachmentPreviewAuthorization,
                ratios: imageRatios, canExportFullHistory: canFetchFullExport,
                onPanel: showPanel, onFind: { dismissPanel(then: .find) },
                onExport: { dismissPanel(then: .export(fullHistory: $0)) })
        }
    }

    var taskSummary: ChatTaskSummary {
        let queue = ChatQueueStatus(turns: model.queuedTurns)
        let presentation = model.presentationState
        return ChatTaskSummary(activity: presentation.title, progressing: presentation.showsProgress,
            queued: queue.waiting, submitting: queue.submitting, uncertain: queue.uncertain, accepted: queue.accepted,
            needsVerification: presentation.needsVerification,
            hasError: presentation.hasError,
            storageIssue: model.localPersistenceIssue != nil || model.queuePersistenceFailed ||
                model.outboxStorageNeedsAttention)
    }

    @ViewBuilder
    var taskSummaryBar: some View {
        let summary = taskSummary
        if summary.needsActionBar && !showsNoticeBar && model.pendingApproval == nil {
            Button { showPanel(summary.kind == .queued ? .queue : .task) } label: {
                HStack(spacing: 8) {
                    Image(systemName: summary.kind == .attention ? "exclamationmark.circle" : "waveform")
                        .foregroundStyle(summary.kind == .attention ? AppTheme.warning : AppTheme.accent)
                    Text(summary.title).font(.caption.weight(.medium)).lineLimit(2)
                    if let detail = summary.detail { Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.up").font(.caption2)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).padding(.horizontal, AppTheme.pageInset)
            .accessibilityElement(children: .combine)
            .accessibilityHint(summary.kind == .queued ? "打开消息队列" : "查看当前会话状态")
        }
    }
}
