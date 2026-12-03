import SwiftUI

/// Full queue editor. Ordering, editing and delivery stay in the Outbox;
/// this view only supplies a complete, bounded surface for all queued turns.
struct ChatQueueManager: View {
    @ObservedObject var model: NativeChatModel
    var onNewConversation: (() -> Void)? = nil
    @ObservedObject var editor: QueueEditorPresentationState
    private var editingID: String? {
        get { editor.editingID }
        nonmutating set { editor.editingID = newValue }
    }
    private var editingText: String {
        get { editor.editingText }
        nonmutating set { editor.editingText = newValue }
    }
    private var editingOriginalText: String {
        get { editor.editingOriginalText }
        nonmutating set { editor.editingOriginalText = newValue }
    }
    @State private var confirmDiscardEdit = false
    @State private var editingError = false
    @State private var confirmingClear = false
    @State private var recoveringID: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var queueStatus: ChatQueueStatus { ChatQueueStatus(turns: model.queuedTurns) }
    private var hasSubmittingTurn: Bool {
        model.attachmentPreparationID != nil || model.queuedTurns.contains { $0.delivery == .submitting || $0.delivery == .accepted }
    }
    private var hasUnsavedEdit: Bool {
        QueueEditorExitPolicy.needsDiscardConfirmation(
            editingID: editingID, original: editingOriginalText, current: editingText)
    }
    private var recoveryLocked: Bool { model.queueRecoveryPaused }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: model.queueAutomaticDispatchPaused
                              ? "pause.circle.fill" : "play.circle.fill")
                            .foregroundStyle(model.queueAutomaticDispatchPaused
                                             ? AppTheme.warning : AppTheme.success)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(editingID != nil ? "编辑中 · 暂停派发"
                                 : (recoveryLocked ? "发送结果未确认 · 已暂停队列"
                                    : (model.queueAutomaticDispatchPaused
                                        ? "自动续发已暂停" : "自动续发已开启")))
                                .font(.subheadline.weight(.semibold))
                            Text(editingID != nil
                                 ? "保存或取消不会自动发送这条消息。"
                                 : (recoveryLocked
                                    ? "发送状态需要确认，自动发送暂时暂停。"
                                    : (model.queueAutomaticDispatchPaused
                                        ? "已按你的设置手动暂停自动续发。"
                                        : "当前回复结束后，将按顺序自动发送。")))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Toggle("自动续发", isOn: Binding(
                            get: { !model.queueAutomaticDispatchPaused },
                            set: { model.setQueueAutomaticDispatchPaused(!$0) }))
                            .labelsHidden()
                            .disabled(editingID != nil || recoveryLocked)
                            .accessibilityLabel("自动续发排队消息")
                            .accessibilityHint(recoveryLocked
                                ? "请先同步发送状态，确认后才能继续队列"
                                : (editingID != nil ? "请先保存或取消队列编辑" : ""))
                    }
                    NavigationLink {
                        OutboxDeliveryDetails(model: model, onNewConversation: onNewConversation)
                    } label: {
                        Label(model.canConfirmPendingEndedLocally ? "核对上一条消息" : "发送与本地数据",
                              systemImage: "checkmark.shield")
                    }
                    .disabled(editingID != nil)
                    .accessibilityHint("查看消息送达情况和本地保存问题，不会自动重发消息")
                    if let refusal = model.queueClearRefusal {
                        Label(refusal, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(AppTheme.warning)
                    }
                    if model.queuePersistenceFailed {
                        Label("队列写入失败；当前改动重启后可能丢失。",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(AppTheme.warning)
                    }
                }

                Section {
                    if !queueStatus.isEmpty {
                        Label(queueStatus.summary, systemImage: queueStatus.needsAttention
                              ? "exclamationmark.triangle.fill" : "tray.full")
                            .font(.caption)
                            .foregroundStyle(queueStatus.needsAttention
                                             ? AppTheme.warning : Color.secondary)
                            .accessibilityLabel(queueStatus.summary)
                    }
                    if model.queuedTurns.isEmpty {
                        ContentUnavailableView {
                            Label("队列为空", systemImage: "text.line.first.and.arrowtriangle.forward")
                        } description: {
                            Text("回复进行中发送的消息会出现在这里。")
                        }
                        .frame(maxWidth: .infinity, minHeight: 140)
                        .listRowBackground(Color.clear)
                    }
                    if hasSubmittingTurn {
                        Label("队列中有正在提交或已提交的消息，暂不能清空。",
                              systemImage: "lock.shield")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if model.queuedTurns.first?.delivery == .uncertain {
                        Label("队首消息尚未确认送达。先同步会话，确认没有这条消息后再重试，避免重复发送。",
                              systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(AppTheme.warning)
                            .padding(.vertical, 8)
                    }
                    ForEach(Array(model.queuedTurns.enumerated()), id: \.element.id) { index, turn in
                        if editingID == turn.id {
                            queueEditor(turn, index: index)
                                .moveDisabled(true)
                                .deleteDisabled(true)
                        } else {
                            queueRow(turn, index: index)
                                .moveDisabled(editingID != nil || model.attachmentPreparationID != nil || turn.delivery != .waiting)
                                .deleteDisabled(editingID != nil || model.attachmentPreparationID == turn.id || turn.delivery == .submitting || turn.delivery == .accepted)
                        }
                    }
                    .onMove(perform: move)
                    .onDelete(perform: delete)
                } header: {
                    Text("队列 · \(queueStatus.total) 条")
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("消息队列")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("完成") { requestDismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("清空", role: .destructive) {
                        confirmingClear = true
                    }
                    .disabled(model.queuedTurns.isEmpty || editingID != nil || hasSubmittingTurn)
                }
            }
            // Empty/uncertain states are List rows. They must not cover
            // the auto-dispatch switch, toolbar, or queue action buttons.
            .interactiveDismissDisabled(editingID != nil)
            // Closing the sheet detaches only its presentation. The session's
            // editor lease and unsaved text remain intact for the next open.
            .alert("未保存队列修改", isPresented: $confirmDiscardEdit) {
                Button("继续编辑", role: .cancel) {}
                Button("放弃修改", role: .destructive) {
                    cancelEditing()
                    dismiss()
                }
            } message: {
                Text("排队消息的编辑还没有保存。放弃不会删除原队列条目或附件。")
            }
            .confirmationDialog("清空全部排队消息？", isPresented: $confirmingClear,
                                titleVisibility: .visible) {
                Button("清空 \(model.queuedTurns.count) 条消息", role: .destructive) {
                    model.setQueuedTurns([])
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("这会移除所有待发送正文和附件引用，且无法撤销。")
            }
        }
    }

    private func queueRow(_ turn: ChatQueuedTurn, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(index == 0 ? "下一条" : "\(index + 1)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(index == 0 ? AppTheme.accent : Color.secondary)
                    .frame(minWidth: 34, alignment: .leading)
                Text(turn.text.isEmpty || turn.text == NativeChatModel.attachmentOnlyText
                     ? "（仅附件）" : turn.text)
                    .font(.subheadline)
                    .lineLimit(4)
                Spacer(minLength: 0)
            }
            if !turn.attachmentNames.isEmpty {
                Label("\(turn.attachmentNames.count) 个附件", systemImage: "paperclip")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 42)
            }
            if turn.requiresAdmissionMigration {
                Label("旧版队列消息，发送前会保存当前请求设置。",
                      systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 42)
            }
            if turn.delivery != .waiting {
                Label(turn.delivery == .accepted ? "已提交，等待回复" : turn.steerRunID != nil
                      ? (turn.delivery == .submitting ? "正在发送补充指令" : "补充指令结果未确认；不会重发")
                      : (turn.delivery == .submitting ? "正在提交，等待服务端受理"
                         : "发送结果未确认；可按原提交标识安全重试"),
                      systemImage: turn.delivery == .uncertain ? "exclamationmark.triangle" : "clock")
                    .font(.caption2)
                    .foregroundStyle(turn.delivery == .uncertain
                                     ? AppTheme.warning : Color.secondary)
                    .padding(.leading, 42)
            }
            if turn.delivery != .accepted {
                queueActionRow(turn)
                .font(.caption)
                .buttonStyle(.borderless)
                .padding(.leading, 42)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("第 \(index + 1) 条\(deliveryLabel(turn))")
    }

    private func queueActionRow(_ turn: ChatQueuedTurn) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                queueActionButtons(turn)
            }
            .fixedSize(horizontal: true, vertical: false)

            VStack(alignment: .leading, spacing: 0) {
                queueActionButtons(turn)
            }
        }
    }

    @ViewBuilder
    private func queueActionButtons(_ turn: ChatQueuedTurn) -> some View {
        Button {
            guard let snapshot = model.beginQueuedTurnEdit(id: turn.id) else { return }
            editingText = snapshot.composerText
            editingOriginalText = snapshot.composerText
            editingError = false
            editingID = snapshot.id
        } label: {
            Label("编辑", systemImage: "square.and.pencil")
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .disabled(turn.delivery != .waiting || editingID != nil || recoveringID != nil || model.attachmentPreparationID != nil)
        .accessibilityHint(turn.delivery == .uncertain
            ? "发送结果未确认；确认未送达后才能编辑"
            : (turn.delivery == .submitting ? "正在提交，暂时不能编辑" : ""))

        Button {
            recoveringID = turn.id
            Task {
                defer { recoveringID = nil }
                if turn.delivery == .uncertain,
                   model.pendingSend?.queuedTurnID == turn.id {
                    _ = await model.resendPending()
                } else {
                    await model.dispatchSelectedQueuedTurn(id: turn.id)
                }
            }
        } label: {
            Label(recoveringID == turn.id
                  ? "正在同步…"
                  : (turn.delivery == .uncertain
                        ? "安全重试"
                        : (turn.requiresAdmissionMigration ? "迁移并发送" : "立即发送")),
                  systemImage: turn.delivery == .uncertain
                      ? "arrow.clockwise" : "paperplane")
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .disabled(turn.steerRunID != nil || turn.delivery == .submitting || turn.delivery == .accepted || recoveringID != nil || editingID != nil
                  || !model.canDispatchSelectedQueuedTurn(id: turn.id)
                  || (turn.delivery == .waiting && !model.canSend))
        .accessibilityHint(turn.requiresAdmissionMigration
            ? "先把当前会话设置保存到这条旧版消息，再按正常队列流程发送"
            : "")

        if model.canSteerQueuedTurn(id: turn.id) {
            Button {
                Task { await model.steerQueuedTurn(id: turn.id) }
            } label: {
                Label("补充给当前回复", systemImage: "arrow.turn.down.right")
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
        }
    }

    @ViewBuilder
    private func queueEditor(_ turn: ChatQueuedTurn, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("编辑第 \(index + 1) 条排队消息")
                .font(.subheadline.weight(.semibold))
            TextEditor(text: $editor.editingText)
                .font(.body)
                .frame(minHeight: 100, maxHeight: 220)
                .accessibilityLabel("排队消息正文")
            ForEach(Array(turn.attachmentNames.enumerated()), id: \.offset) { _, name in
                Label(name, systemImage: "paperclip")
                    .font(.caption)
            }
            Text("保留原附件和队列位置。编辑期间暂停派发；若回复已结束，可在保存后手动发送。")
                .font(.caption)
                .foregroundStyle(.secondary)
            if editingError {
                Label("未能保存修改，原队列消息未被替换。请重试或取消。",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(AppTheme.warning)
            }
            HStack {
                Button("取消", action: cancelEditing)
                Spacer()
                Button("保存修改") {
                    guard let id = editingID else { return }
                    if model.commitQueuedTurnEdit(id: id, composerText: editingText) {
                        editingID = nil
                        editingText = ""
                        editingOriginalText = ""
                        editingError = false
                    } else {
                        editingError = true
                    }
                }
                .fontWeight(.semibold)
                .disabled(editingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          && turn.attachmentNames.isEmpty)
            }
            .buttonStyle(.borderless)
            .frame(minHeight: 44)
        }
        .padding(.vertical, 6)
    }

    private func requestDismiss() {
        if hasUnsavedEdit {
            confirmDiscardEdit = true
            return
        }
        cancelEditing()
        dismiss()
    }

    private func cancelEditing() {
        if let id = editingID { model.cancelQueuedTurnEdit(id: id) }
        editingID = nil
        editingText = ""
        editingOriginalText = ""
        editingError = false
        confirmDiscardEdit = false
    }

    private func deliveryLabel(_ turn: ChatQueuedTurn) -> String {
        switch turn.delivery {
        case .waiting: return "待发送消息"
        case .submitting: return "正在提交的消息"
        case .uncertain: return "发送结果未确认的消息"
        case .accepted: return "已提交、等待回复的消息"
        }
    }

    private func move(from offsets: IndexSet, to destination: Int) {
        model.setQueuedTurns(ChatQueueOrdering.move(
            model.queuedTurns, fromOffsets: offsets, toOffset: destination))
    }

    private func delete(_ offsets: IndexSet) {
        var next = model.queuedTurns
        for index in offsets.sorted(by: >) where next.indices.contains(index) {
            next.remove(at: index)
        }
        model.setQueuedTurns(next)
    }
}

/// Session-scoped presentation state. Dismissing the queue sheet cannot
/// discard the editor lease or the user's uncommitted text.
@MainActor
final class QueueEditorPresentationState: ObservableObject {
    @Published var editingID: String?
    @Published var editingText = ""
    @Published var editingOriginalText = ""
}
