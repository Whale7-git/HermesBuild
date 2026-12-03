import SwiftUI
import UIKit

extension NativeChatView {
    private var composerStatusMessage: String? {
        if preparingAttachmentSend && !attachments.batch.items.isEmpty {
            return "正在保存消息与附件…"
        }
        if model.draftRecoveryUnreadable { return "暂时无法读取草稿，请在本地数据中重试。" }
        if model.queueRecoveryUnreadable { return "暂时无法保存新消息，请重新读取本地记录。" }
        if model.authenticationRequired { return "新消息可先保存。重新连接后即可发送。" }
        if model.stopping { return "正在停止回复，新消息可排队。" }
        if model.activeTurnRecovery?.terminalStatus != nil && model.uncertain {
            return "回复已结束，正在补齐历史消息。"
        }
        if model.unavailableRunStatusID != nil {
            return "上一条回复暂时失去连接，新消息可先保存。"
        }
        if model.pendingDeliveryIsVerified {
            return "上一条已送达，正在等待回复状态。新消息可先保存。"
        }
        if model.uncertain || model.recoveryRecordsUnreadable {
            if model.syncing || model.loading || model.reconciling {
                return "正在同步消息，新消息可排队。"
            }
            if model.canDeferOlderRunToServerFIFO {
                return "上一条结果仍待同步；新消息会按服务端顺序继续发送。"
            }
            return "正在确认上一条消息，新消息会先保存在本机。"
        }
        if model.cachedHistoryDate != nil {
            return model.syncing ? "正在同步最新消息…" : "正在显示本地历史，新消息将在联网后发送。"
        }
        return nil
    }

    var composerSection: some View {
        ChatComposer(
            // 输入文本由输入框自己持有（见 ChatComposer）：一次按键只失效输入框子树，
            // 不再触发本页重建 + ChatListSnapshot 的 2000 行比较。
            initialDraft: objects.initialDraft,
            draftSync: draftSync,
            insertion: composerInsertion,
            draftStore: draftStore,
            canPersistDraft: { !model.draftRecoveryUnreadable && objects.registry.mayWriteDraft(objects.runtimeKey,
                presentation: objects.presentation) },
            onPersistenceResult: { model.recordLocalWrite($0, kind: .draft) },
            onLocalWriteSuccess: { model.recordSuccessfulLocalWrite(kind: .draft) },
            focused: $composerFocused,
            modelLabel: modelLabel,
            onChooseModel: {
                guard !preparingAttachmentSend else { return }
                composerFocused = false
                showModelPicker = true
            },
            readOnly: !model.canAcceptMessage,
            loading: model.loading,
            running: model.running,
            stopping: model.stopping,
            canStop: model.streamID != nil && !model.submitting,
            canSend: model.canAcceptMessage && attachments.canSend && !preparingAttachmentSend,
            preparingSubmission: preparingAttachmentSend && !attachments.batch.items.isEmpty,
            hasReadyAttachments: attachments.canSend && !attachments.batch.items.isEmpty,
            hasAttachmentItems: !attachments.batch.items.isEmpty || attachments.isImporting ||
                attachments.errorMessage != nil || attachments.lastPersistenceResult?.failure != nil,
            onSend: { text in
                guard !preparingAttachmentSend, model.canAcceptMessage, visible, attachments.canSend else {
                    // ChatComposer claims the tap synchronously. Release that
                    // lease on every rejection path, including races where the
                    // rendered button was enabled but this action is no longer
                    // valid.
                    draftSync = ChatComposerDraftSync(
                        token: draftSync.token &+ 1, text: text,
                        onlyIfCurrent: text)
                    showToast(model.error ?? "当前消息还不能保存，请重新打开会话后重试。")
                    return
                }
                preparingAttachmentSend = true
                defer { preparingAttachmentSend = false }
                let localBatch = attachments.batch.persistedValue
                syncedDraft = text
                model.draft = text
                userIDBeforeSend = model.latestSubmissionFocus?.localID
                pendingUserTurnFocus = !model.running
                let accepted = model.admitMessage(localAttachments: localBatch)
                if accepted && (model.draft.isEmpty || model.draft != text) {
                    // Local admission is synchronous and has already cleared
                    // the model draft. Clear the mounted editor in the same
                    // action so a host publication cannot make the tap look
                    // ignored and encourage a duplicate submission.
                    syncedDraft = ""
                    draftSync = ChatComposerDraftSync(
                        token: draftSync.token &+ 1, text: "",
                        onlyIfCurrent: text)
                } else if accepted {
                    // The Outbox row is durable. If the separate draft cleanup
                    // could not be verified, keep the editor contents instead
                    // of pretending they were safely cleared.
                    pendingUserTurnFocus = false
                    model.notice = "消息已保存；原草稿清理失败，正文仍保留在输入框。"
                    draftSync = ChatComposerDraftSync(
                        token: draftSync.token &+ 1, text: text,
                        onlyIfCurrent: text)
                } else {
                    pendingUserTurnFocus = false
                    draftSync = ChatComposerDraftSync(
                        token: draftSync.token &+ 1, text: text,
                        onlyIfCurrent: text)
                    showToast(model.error ?? "消息未保存，请检查本地存储。")
                }
            },
            onStop: { Task { await model.stop() } },
            onAttach: {
                pendingHomeAttachmentIntent = nil
                showAttachInfo = true
            },
            attachments: AnyView(
                AttachmentComposerBar(model: attachments,
                    isLocked: !model.canAcceptMessage || preparingAttachmentSend,
                    showsPicker: false)
                    .padding(.top, 8)
            ),
            attachmentMenu: AnyView(
                AttachmentComposerBar(model: attachments,
                    isLocked: !model.canAcceptMessage || preparingAttachmentSend,
                    showsItems: false, launchPicker: attachmentPickerTrigger,
                    onLaunchPickerReset: { attachmentPickerTrigger = 0 },
                    launchPickerIntent: pendingHomeAttachmentIntent,
                    onLaunchPickerPresented: { intent in
                        guard pendingHomeAttachmentIntent?.id == intent.id,
                              app.currentSessionID == sessionID,
                              intent.owns(instanceID: app.historyInstanceID,
                                          accountScope: app.historyAccountScope,
                                          sessionID: sessionID) else { return }
                        app.acknowledgeHomeAttachmentIntent(intent.id)
                    },
                    onLaunchPickerFinished: { intent in
                        guard pendingHomeAttachmentIntent?.id == intent.id,
                              app.currentSessionID == sessionID else { return }
                        pendingHomeAttachmentIntent = nil
                        consumedHomeAttachmentIntent = intent.id
                    })
            ),
            readOnlyMessage: composerStatusMessage,
            // Keep routine history sync quiet while preserving actionable notices.
            quietReadOnlyNotice: model.cachedHistoryDate != nil && model.syncing
                && model.error == nil && !model.uncertain && !model.hasPendingSend
                && !model.authenticationRequired && !model.runRecoveryNoticeShown
                && model.localPersistenceIssue == nil && !model.queuePersistenceFailed
                && !model.outboxStorageNeedsAttention,
            sendMode: Binding(get: { model.sendMode }, set: { model.sendMode = $0 }),
            contextPressure: ChatContextPressure(usage: model.transcript.usage),
            onShowContextUsage: {
                composerFocused = false
                showUsage = true
            },
            onInsertCompressCommand: {
                // The composer owns the insertion token; the parent only
                // dismisses its own sheets before focus is restored.
                showUsage = false
            }
        )
    }
}
