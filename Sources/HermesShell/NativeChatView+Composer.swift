import SwiftUI
import UIKit

extension NativeChatView {
    private var composerStatusMessage: String? {
        if preparingAttachmentSend && !attachments.batch.items.isEmpty {
            return "正在保存消息与附件…"
        }
        if model.draftRecoveryUnreadable { return "暂时无法读取草稿，请在本地数据中重试。" }
        if model.authenticationRequired { return "消息可保存，重新连接后发送。" }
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
                guard !preparingAttachmentSend, model.canAcceptMessage, visible, attachments.canSend,
                      objects.registry.owns(objects.runtimeKey, presentation: objects.presentation) else { return }
                let ticket = UUID()
                let localBatch = attachments.batch.persistedValue
                attachmentSendTicket = ticket
                preparingAttachmentSend = true
                syncedDraft = text
                model.draft = text
                attachmentSendTask = Task {
                    defer {
                        if attachmentSendTicket == ticket {
                            preparingAttachmentSend = false
                            attachmentSendTask = nil
                        }
                    }
                    guard !Task.isCancelled, visible, model.sessionID == sessionID,
                          attachmentSendTicket == ticket, model.draft == text,
                          objects.registry.owns(objects.runtimeKey, presentation: objects.presentation) else { return }
                    userIDBeforeSend = model.latestSubmissionFocus?.localID
                    pendingUserTurnFocus = !model.running
                    let accepted = await model.acceptMessage(localAttachments: localBatch)
                    if !accepted { pendingUserTurnFocus = false }
                    if accepted, objects.registry.owns(objects.runtimeKey, presentation: objects.presentation) {
                        attachments.consumeAdmittedIDs(Set(localBatch.items.map(\.id)))
                    }
                }
            },
            onStop: { Task { await model.stop() } },
            onAttach: { showAttachInfo = true },
            attachments: AnyView(
                AttachmentComposerBar(model: attachments,
                    isLocked: !model.canAcceptMessage || preparingAttachmentSend,
                    showsPicker: false)
                    .padding(.top, 8)
            ),
            attachmentMenu: AnyView(
                AttachmentComposerBar(model: attachments,
                    isLocked: !model.canAcceptMessage || preparingAttachmentSend,
                    showsItems: false, launchPicker: attachmentPickerTrigger)
            ),
            readOnlyMessage: composerStatusMessage,
            // Silent verified cache warmup; the editor still stays read-only
            // until the server GET establishes authority. Keep all problems
            // visible as actionable, persistent UI states.
            quietReadOnlyNotice: model.cachedHistoryDate != nil && model.syncing
                && model.error == nil && !model.uncertain && !model.hasPendingSend
                && !model.authenticationRequired && !model.runRecoveryNoticeShown
                && model.localPersistenceIssue == nil && !model.queuePersistenceFailed,
            sendMode: Binding(get: { model.sendMode }, set: { model.sendMode = $0 }),
            queuedText: model.queuedText,
            canSendQueued: model.canSend,
            onSendQueued: { Task { await model.flushQueuedIfNeeded() } },
            queuedTurns: model.queuedTurns,
            onSendQueuedTurn: { id in
                Task {
                    await model.dispatchSelectedQueuedTurn(id: id)
                }
            },
            onEditQueuedTurn: { _ in
                // Edit in the queue itself, never replace a separate draft.
                composerFocused = false
                showQueueManager = true
            },
            onManageQueue: {
                composerFocused = false
                showQueueManager = true
            },
            onRemoveQueuedTurn: { model.removeQueuedTurn(id: $0) },
            contextPressure: ChatContextPressure(usage: model.transcript.usage),
            onShowContextUsage: {
                composerFocused = false
                showUsage = true
            },
            onInsertCompressCommand: {
                // The composer owns the insertion token; the parent only
                // dismisses its own sheets before focus is restored.
                showUsage = false
            },
            showsQueueSummary: false
        )
    }
}
