import SwiftUI
import UIKit

extension NativeChatView {
    // MARK: thread

    var thread: some View {
        ZStack {
            StableChatScrollView(
                snapshot: ChatListSnapshot(
                    items: items, itemsStamp: timeline.itemsStamp, states: cellStates,
                    actionsEnabled: model.canSend && !app.sessionActionBusy,
                    capabilities: objects.gateway.capabilities,
                    status: model.presentationState, olderOffset: model.olderOffset,
                    loadingOlder: isLoadingOlder,
                    canLoadOlder: model.canLoadOlderHistory && !isLoadingOlder,
                    olderLimitReached: model.olderLimitReached,
                    dynamicTypeSize: dynamicTypeSize, colorScheme: colorScheme,
                    focusedRowID: activeFindRowID ?? attachmentHighlight,
                    findQuery: showFind ? findQuery : "",
                    findOrdinal: activeFindRowID.flatMap { findOrdinal(for: $0) },
                    canResendPending: model.canResendPending,
                    pendingMessageID: model.pendingSend?.id,
                    pendingBusy: model.loading || model.syncing || model.reconciling || model.submitting),
                isGenerating: model.running,
                command: scrollCommand,
                row: { item in
                    AnyView(ChatRowCell(
                        item: item,
                        actionsEnabled: model.canSend && !app.sessionActionBusy,
                        capabilities: objects.gateway.capabilities,
                        baseURL: objects.gateway.attachmentBaseURL,
                        sessionID: sessionID,
                        attachmentAuthorization: objects.gateway.attachmentPreviewAuthorization,
                        placeholderScope: displayScope,
                        imageRatios: imageRatios, imageRatioScope: displayScope,
                        onAction: forkAction,
                        onCopyReply: { id in
                            copy(ChatTimeline.replyText(endingAt: id, messages: model.transcript.messages),
                                 label: "已复制已加载的回复")
                        },
                        onCopyProcess: { id in
                            copy(ChatTimeline.replyProcessText(
                                endingAt: id, messages: model.transcript.messages),
                                 label: "已复制整轮过程")
                        },
                        onShareReply: { id in shareReply(endingAt: id) },
                        onQuote: { message in quote(message) },
                        onOpenReader: { message in
                            guard ChatReaderPresentationPolicy.canPresent(
                                isStreaming: item.isStreaming,
                                text: ChatTimeline.replyText(
                                    endingAt: message.id,
                                    messages: model.transcript.messages)) else { return }
                            let anchor = ChatTimeline.replyAnchor(
                                for: message.id, messages: model.transcript.messages)
                            showPanel(.reader(model.transcript.messages.first {
                                $0.id == anchor
                            } ?? message))
                        },
                        onCopy: { text, label in copy(text, label: label) },
                        state: cellStateBinding(for: item.id),
                        findQuery: showFind ? findQuery : "",
                        activeFindOrdinal: findOrdinal(for: item.id),
                        canResendPending: model.canResendPending,
                        pendingMessageID: model.pendingSend?.id,
                        pendingBusy: model.loading || model.syncing || model.reconciling || model.submitting,
                        onResendPending: { id in
                            Task {
                                guard model.pendingSend?.id == id else { return }
                                _ = await model.resendPending()
                            }
                        },
                        onDiscardPending: { id in
                            guard model.pendingSend?.id == id else { return }
                            model.discardPending()
                        }
                    )
                    .overlay {
                        if item.id == activeFindRowID || item.id == attachmentHighlight {
                            RoundedRectangle(cornerRadius: 12).strokeBorder(AppTheme.accent.opacity(0.6), lineWidth: 2)
                                .padding(.horizontal, 8).allowsHitTesting(false)
                        }
                    }
                    .tint(AppTheme.accent)
                    .environment(\.colorScheme, colorScheme))
                },
                footer: {
                    AnyView(ChatStatusFooter(state: model.presentationState)
                    .tint(AppTheme.accent)
                    .environment(\.colorScheme, colorScheme))
                },
                onDistance: note,
                onLoadOlder: loadOlderIfNeeded,
                onBackgroundTap: { composerFocused = false },
                onReadingPosition: { value in
                    if !restoringReading && !showFind { readingStore.save(value) }
                },
                onUserScroll: {
                    controllerBox.value?.cancelFindNavigation()
                    restoreCancelled = true
                    restoringReading = false
                    pendingUserTurnFocus = false
                    focusedUserTurnID = nil
                    focusedUserTurnProof = nil
                },
                onControllerReady: { controllerBox.value = $0 },
                onFindLocationUnavailable: { showToast("该命中暂未能精确定位，请查看消息高亮") }
            )

            if items.isEmpty {
                if model.loading {
                    ProgressView("正在同步…")
                } else if showsFullPageFailure {
                    failedState
                } else if !model.running {
                    emptyState
                }
            }
        }
        .overlay(alignment: .bottom) {
            if !scroll.following { jumpBar }
        }
    }

    private func note(_ offset: Double) {
        var next = scroll
        guard next.update(distanceFromBottom: offset) else { return }
        scroll = next
    }

    private func cellStateBinding(for id: String) -> Binding<ChatCellState> {
        Binding(
            get: { cellStates[id] ?? ChatCellState() },
            set: { cellStates[id] = $0 }
        )
    }

    var cellStateStore: ChatCellStateStore {
        let key = objects.runtimeKey
        return ChatCellStateStore(instanceID: key.instanceID,
                                  accountScope: key.accountScope, sessionID: key.sessionID)
    }

    func restoreCollapsedCells() {
        let saved = cellStateStore.loadCollapsed()
        guard !saved.isEmpty else { return }
        for id in saved where cellStates[id] == nil {
            var state = ChatCellState()
            state.collapsed = true
            cellStates[id] = state
        }
    }

    func prepareResumeHint() {
        guard let position = initialReadingPosition, position.following == false else { return }
        let messages = model.transcript.messages.map { message in
            ReadingResumeMessage(rowID: "m-\(message.id)",
                                 timestamp: message.timestamp.map { Date(timeIntervalSince1970: $0) },
                                 text: message.content)
        }
        resumeHint = ReadingResumeSummaryBuilder.make(position: position, messages: messages)
        resumePosition = position
    }

    func retirePagination() {
        paginationOwnership.retire()
        paginationTask?.cancel()
        paginationTask = nil
        controllerBox.value?.notePaginationEnded()
        isLoadingOlder = false
    }

    private func loadOlderIfNeeded() {
        guard visible, !restoringReading, !isLoadingOlder,
              model.canLoadOlderHistory, paginationTask == nil else { return }
        let ticket = paginationOwnership.begin()
        let changeToken = app.activeChangeToken
        let scopedSession = sessionID
        let scopedInstance = displayScope
        isLoadingOlder = true
        controllerBox.value?.notePaginationBegan()
        paginationTask = Task {
            await model.loadOlder()
            do { try await Task.sleep(nanoseconds: 60_000_000) }
            catch { return }
            guard !Task.isCancelled, paginationOwnership.owns(ticket),
                  visible, app.activeChangeToken == changeToken,
                  app.currentSessionID == scopedSession,
                  app.historyInstanceID + "|" + app.historyAccountScope == scopedInstance
            else { return }
            paginationOwnership.retire()
            paginationTask = nil
            controllerBox.value?.notePaginationEnded()
            isLoadingOlder = false
        }
    }

    func loadOlderForFind() {
        guard showFind else { return }
        loadOlderIfNeeded()
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            HermesLogo(size: 48)
                .padding(.bottom, 8)
            Text("今天想让 Hermes 做什么？")
                .font(.system(.title2, design: .default, weight: .semibold))
                .multilineTextAlignment(.center)
            Text("提问、写代码，或者把任务交给 Agent。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(.horizontal, AppTheme.pagePadding)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }

    private var failedState: some View {
        ContentUnavailableView {
            Label("暂时无法连接", systemImage: "wifi.exclamationmark")
        } description: {
            Text(model.error ?? "请检查网络后再试。")
        } actions: {
            Button("重试") { Task { await model.refresh() } }
                .buttonStyle(.borderedProminent)
                .disabled(model.loading)
            Button("查看本地历史") { Task { await model.load() } }
                .disabled(model.loading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppTheme.canvas)
    }
    private var jumpBar: some View {
        HStack(spacing: 10) {
            Spacer(minLength: 0)
            Button { showMessageNavigation = true } label: {
                Image(systemName: "list.bullet.rectangle")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(width: 38, height: 38)
                    .background(AppTheme.surface, in: Circle())
                    .overlay(Circle().strokeBorder(AppTheme.hairline.opacity(0.75), lineWidth: 0.7))
            }
            .buttonStyle(.plain)
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityLabel("浏览会话关键节点")
            .accessibilityHint("在独立目录中按关键节点浏览，不改变当前回复状态")
            Button { goToLatest(animated: true) } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 15, weight: .semibold))
                    if scroll.hasUnreadContent {
                        Text("新回复").font(.caption.weight(.medium))
                    }
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, scroll.hasUnreadContent ? 12 : 0)
                .frame(minWidth: 38, minHeight: 38)
                .background(scroll.hasUnreadContent ? AppTheme.selectionFill : AppTheme.surface,
                            in: Capsule())
                .overlay(Capsule().strokeBorder(
                    scroll.hasUnreadContent ? AppTheme.accent.opacity(0.55)
                                            : AppTheme.hairline.opacity(0.75),
                    lineWidth: scroll.hasUnreadContent ? 1 : 0.7))
            }
            .buttonStyle(.plain)
            .frame(minHeight: 44)
            .accessibilityLabel(scroll.hasUnreadContent ? "有新回复，回到最新消息" : "回到最新消息")
            .accessibilityValue(scroll.hasUnreadContent ? "有未读新内容" : "正在阅读历史")
        }
        .padding(.trailing, 14)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .frame(height: 48, alignment: .bottom)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16),
                   value: scroll.hasUnreadContent)
        .transition(.opacity)
    }
    private func forkAction(_ message: ChatMessage, regenerate: Bool) {
        guard model.canSend, !app.sessionActionBusy else { return }
        do {
            let plan = try regenerate
                ? MessageForkPlan.regenerate(messageID: message.id, messages: model.transcript.messages)
                : MessageForkPlan.edit(messageID: message.id, messages: model.transcript.messages)
            Task { await app.forkMessage(plan, from: sessionID) }
        } catch { showToast(HermesErrorPresentation.userMessage(for: error)) }
    }

    private func quote(_ message: ChatMessage) {
        guard model.canAcceptMessage else {
            showToast("暂时无法保存草稿")
            return
        }
        guard let reference = ChatQuote.reference(for: message) else {
            showToast("这条消息没有可引用的文字")
            return
        }
        composerInsertion = ChatComposerInsertion(
            token: composerInsertion.token &+ 1, quote: reference)
    }

    func shareReply(endingAt id: String) {
        guard let file = makeReplyShareFile(endingAt: id) else { return }
        export.sharingFile = file
    }

    func makeReplyShareFile(endingAt id: String) -> SharedTemporaryFile? {
        let text = ChatTimeline.replyText(endingAt: id, messages: model.transcript.messages)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showToast("这条回复没有可分享的文字")
            return nil
        }
        let base = currentTitle.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !"/\\:".unicodeScalars.contains($0)
        }.map(String.init).joined().prefix(40)
        let leaf = (base.isEmpty ? "Hermes 回复" : String(base) + " · 回复") + ".md"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("HermesReply-" + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let file = url.appendingPathComponent(leaf)
            try text.write(to: file, atomically: true, encoding: .utf8)
            return SharedTemporaryFile(url: file)
        } catch {
            showToast("生成分享文件失败：\(HermesErrorPresentation.userMessage(for: error))")
            return nil
        }
    }
    // MARK: scroll helpers

    func issueScroll(to targetID: String?, offset: Double = 0, findOrdinal: Int? = nil,
                     focusTurn: Bool = false, animated: Bool = false) {
        scrollCommand = ChatScrollCommand(
            sequence: scrollCommand.sequence &+ 1, animated: animated, targetID: targetID,
            offsetInRow: offset, findOrdinal: findOrdinal, focusTurn: focusTurn)
    }

    func goToLatest(animated: Bool) {
        cancelAutomaticTurnFocus()
        restoreCancelled = true
        restoringReading = false
        scroll.jumpToLatest()
        issueScroll(to: nil, animated: animated && !reduceMotion)
    }
    func cancelAutomaticTurnFocus() {
        pendingUserTurnFocus = false
        focusedUserTurnID = nil
        focusedUserTurnProof = nil
    }

    func navigate(to id: String, offset: Double = 0, findOrdinal: Int? = nil,
                  restoring: Bool = false) {
        if !restoring { restoreCancelled = true; restoringReading = false }
        cancelAutomaticTurnFocus()
        scroll.update(distanceFromBottom: ChatScrollState.detachThreshold + 1)
        issueScroll(to: id, offset: offset, findOrdinal: findOrdinal)
    }

    func restoreReadingPosition() async {
        await restoreReadingPosition(initialReadingPosition)
    }

    func restoreReadingPosition(_ position: ChatReadingPosition?) async {
        guard let position, !position.following,
              scenePhase == .active, !restoringReading, !restoreCancelled, !Task.isCancelled else { return }
        restoringReading = true
        defer { restoringReading = false }
        for page in 0...12 {
            guard visible, scenePhase == .active, !restoreCancelled, !Task.isCancelled else { return }
            if items.contains(where: { $0.id == position.rowID }) {
                navigate(to: position.rowID, offset: position.offsetInRow, restoring: true)
                return
            }
            guard page < 12, model.canLoadOlderHistory else { break }
            let before = model.olderOffset
            await model.loadOlder()
            if model.olderOffset >= before { break }
        }
        if visible && !restoreCancelled && !Task.isCancelled { showToast("上次位置尚未载入，可在菜单中重试恢复。") }
    }
}
