import SwiftUI
import UIKit

extension NativeChatView {
    private var composerStorageBlocked: Bool {
        model.draftRecoveryUnreadable || model.queueRecoveryUnreadable
    }

    private var composerBlockerMessage: String? {
        if model.authenticationRequired { return "登录状态已失效。消息会先保存在本机，重新登录后继续发送。" }
        if model.readOnly { return "当前会话来自其他端。消息会先保存在本机，随后自动迁移到可写会话发送。" }
        if model.draftRecoveryUnreadable { return "草稿暂时无法读取，请在“发送与本地数据”中重试。" }
        if model.queueRecoveryUnreadable { return "本地发送记录暂时无法读取，请在“发送与本地数据”中重试。" }
        return nil
    }

    var composerSection: some View {
        ChatComposer(
            initialDraft: objects.initialDraft, draftSync: draftSync, insertion: composerInsertion, draftStore: draftStore, canPersistDraft: { !model.draftRecoveryUnreadable && objects.registry.mayWriteDraft(objects.runtimeKey, presentation: objects.presentation) },
            onPersistenceResult: { model.recordLocalWrite($0, kind: .draft) }, onLocalWriteSuccess: { model.recordSuccessfulLocalWrite(kind: .draft) }, focused: $composerFocused, modelLabel: modelLabel,
            onChooseModel: {
                guard !preparingAttachmentSend else { return }
                composerFocused = false
                showPanel(.models)
            }, readOnly: composerStorageBlocked, loading: model.loading, running: model.running, stopping: model.stopping, canStop: model.streamID != nil && !model.submitting, canSend: model.canAcceptMessage && attachments.canSend && !preparingAttachmentSend,
            preparingSubmission: preparingAttachmentSend && !attachments.batch.items.isEmpty, hasReadyAttachments: attachments.canSend && !attachments.batch.items.isEmpty,
            hasAttachmentItems: !attachments.batch.items.isEmpty || attachments.isImporting || attachments.errorMessage != nil || attachments.lastPersistenceResult?.failure != nil,
            onSend: { text in
                guard !preparingAttachmentSend, model.canAcceptMessage, visible, attachments.canSend else {
                    syncedDraft = text
                    draftSync = ChatComposerDraftSync(token: draftSync.token &+ 1, text: text, onlyIfCurrent: text)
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
                    syncedDraft = ""
                    draftSync = ChatComposerDraftSync(token: draftSync.token &+ 1, text: "", onlyIfCurrent: text)
                } else if accepted {
                    pendingUserTurnFocus = false
                    model.notice = "消息已保存；原草稿清理失败，正文仍保留在输入框。"
                    draftSync = ChatComposerDraftSync(token: draftSync.token &+ 1, text: text, onlyIfCurrent: text)
                } else {
                    pendingUserTurnFocus = false
                    syncedDraft = text
                    draftSync = ChatComposerDraftSync(token: draftSync.token &+ 1, text: text, onlyIfCurrent: text)
                    showToast(model.error ?? "消息未保存，请检查本地存储。")
                }
            }, onStop: { Task { await model.stop() } },
            attachments: AnyView(
                AttachmentComposerBar(
                    model: attachments, isLocked: !model.canAcceptMessage || preparingAttachmentSend, launchPicker: attachmentPickerTrigger, onLaunchPickerReset: { attachmentPickerTrigger = 0 }, launchPickerIntent: pendingHomeAttachmentIntent,
                    onLaunchPickerPresented: { intent in
                        guard pendingHomeAttachmentIntent?.id == intent.id, app.currentSessionID == sessionID, intent.owns(instanceID: app.historyInstanceID, accountScope: app.historyAccountScope, sessionID: sessionID) else { return }
                        app.acknowledgeHomeAttachmentIntent(intent.id)
                    },
                    onLaunchPickerFinished: { intent in
                        guard pendingHomeAttachmentIntent?.id == intent.id, app.currentSessionID == sessionID else { return }
                        pendingHomeAttachmentIntent = nil
                    }
                ).padding(.top, 8)), readOnlyMessage: composerBlockerMessage,
            quietReadOnlyNotice: model.cachedHistoryDate != nil && model.syncing,
            sendMode: Binding(get: { model.sendMode }, set: { model.sendMode = $0 }), contextPressure: ChatContextPressure(usage: model.transcript.usage),
            onShowContextUsage: {
                composerFocused = false
                showPanel(.usage)
            }, onInsertCompressCommand: { closePanel() })
    }
}
