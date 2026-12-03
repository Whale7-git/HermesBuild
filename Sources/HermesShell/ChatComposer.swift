import SwiftUI

/// 输入框文本的外部同步指令。父视图只在「确实要改写输入框」时递增 token：
/// 发送成功后清空、分支预填。按键本身完全不经过父视图与模型。
///
/// 性能原因：`draft` 原先挂在 `NativeChatModel`（ObservableObject）上，每敲一个字都会
/// 让整个会话页失效——重建 `ChatListSnapshot` 并对 2000 行做 `==` 比较。现在文本由
/// 输入框自己持有（本视图的 `@State`），一次按键只让输入框子树失效。
struct ChatComposerDraftSync: Equatable {
    var token = 0
    var text = ""
    /// 仅当输入框当前内容等于该值时才覆盖。
    /// 用于「发送成功后清空」：期间用户新敲的字不能被清空逻辑吞掉
    /// （与原 `if draft == composerText { draft = "" }` 语义一致）。
    var onlyIfCurrent: String? = nil
    /// 仅当输入框当前为空时才覆盖。
    /// 用于「发送失败回填」：用户已经开始重新输入时不要再盖掉他的字
    /// （与原 `if draft.isEmpty { draft = originalDraft }` 语义一致）。
    var onlyIfEmpty = false
}

struct ChatComposer: View {
    var draftSync = ChatComposerDraftSync()
    var insertion = ChatComposerInsertion()
    /// 草稿落盘（与模型同一作用域键）。按键期间由本视图防抖写入，
    /// 保证进程被杀后仍能恢复，同时不再逐字触发模型发布。
    var draftStore: ChatDraftStore? = nil
    var canPersistDraft: () -> Bool = { true }
    /// Reports only a failure category to the chat page; draft text stays local.
    var onPersistenceResult: (LocalStoreWriteResult) -> Void = { _ in }
    var onLocalWriteSuccess: () -> Void = {}
    @Binding var focused: Bool
    let modelLabel: String
    let onChooseModel: () -> Void
    let readOnly: Bool
    let loading: Bool
    let running: Bool
    let stopping: Bool
    let canStop: Bool
    let canSend: Bool
    let preparingSubmission: Bool
    var hasReadyAttachments = false
    var hasAttachmentItems = false
    /// 提交回调带上当前文本：文本不再存在模型里逐字同步。
    let onSend: (String) -> Void
    let onStop: () -> Void
    let onAttach: () -> Void
    var attachments: AnyView? = nil
    var attachmentMenu: AnyView? = nil
    var readOnlyMessage: String? = nil
    /// Hide the routine cache-verification banner, not the read-only gate.
    /// Auth failures, uncertain sends and local persistence failures remain visible.
    var quietReadOnlyNotice = false
    /// 运行中发送语义；由模型持有，输入栏只负责切换。
    @Binding var sendMode: ChatSendMode
    var contextPressure: ChatContextPressure? = nil
    var onShowContextUsage: () -> Void = {}
    var onInsertCompressCommand: () -> Void = {}
    @State private var text: String
    @State private var quoteReference: ChatQuote.Reference?
    @State private var quoteExpanded = false
    private var persistedText: String {
        ChatQuote.assemble(quoteReference, reply: text)
    }
    @State private var sendTick = 0
    @State private var stopTick = 0
    @State private var composing = false
    /// A tap is claimed synchronously. The lease is released only after the
    /// parent's draft-sync rewrite reaches this view, preventing a second tap
    /// from creating another durable admission during that update window.
    @State private var submissionInFlight = false
    @State private var caretOffset = 0
    @State private var commandInsertion: ChatDraftCommandInsertion?
    @State private var pendingCommand: String?
    @AppStorage("chatReturnSends") private var returnSends = true
    /// A-04：动画必须响应「减弱动态效果」。
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(initialDraft: String, draftSync: ChatComposerDraftSync = ChatComposerDraftSync(),
         insertion: ChatComposerInsertion = ChatComposerInsertion(),
         draftStore: ChatDraftStore? = nil,
         canPersistDraft: @escaping () -> Bool = { true },
         onPersistenceResult: @escaping (LocalStoreWriteResult) -> Void = { _ in },
         onLocalWriteSuccess: @escaping () -> Void = {},
         focused: Binding<Bool>, modelLabel: String = "默认模型",
         onChooseModel: @escaping () -> Void = {},
         readOnly: Bool, loading: Bool,
         running: Bool, stopping: Bool, canStop: Bool, canSend: Bool,
         preparingSubmission: Bool = false,
         hasReadyAttachments: Bool = false, hasAttachmentItems: Bool = false,
         onSend: @escaping (String) -> Void, onStop: @escaping () -> Void,
         onAttach: @escaping () -> Void, attachments: AnyView? = nil, attachmentMenu: AnyView? = nil,
         readOnlyMessage: String? = nil,
         quietReadOnlyNotice: Bool = false,
         sendMode: Binding<ChatSendMode>,
         contextPressure: ChatContextPressure? = nil,
         onShowContextUsage: @escaping () -> Void = {},
         onInsertCompressCommand: @escaping () -> Void = {}) {
        self.draftSync = draftSync
        self.insertion = insertion
        self.draftStore = draftStore
        self.canPersistDraft = canPersistDraft
        self.onPersistenceResult = onPersistenceResult
        self.onLocalWriteSuccess = onLocalWriteSuccess
        _focused = focused
        self.modelLabel = modelLabel
        self.onChooseModel = onChooseModel
        self.readOnly = readOnly
        self.loading = loading
        self.running = running
        self.stopping = stopping
        self.canStop = canStop
        self.canSend = canSend
        self.preparingSubmission = preparingSubmission
        self.hasReadyAttachments = hasReadyAttachments
        self.hasAttachmentItems = hasAttachmentItems
        self.onSend = onSend
        self.onStop = onStop
        self.onAttach = onAttach
        self.attachments = attachments
        self.attachmentMenu = attachmentMenu
        self.readOnlyMessage = readOnlyMessage
        self.quietReadOnlyNotice = quietReadOnlyNotice
        _sendMode = sendMode
        self.contextPressure = contextPressure
        self.onShowContextUsage = onShowContextUsage
        self.onInsertCompressCommand = onInsertCompressCommand
        let decoded = ChatQuote.splitDraft(initialDraft)
        _text = State(initialValue: decoded.reply)
        _quoteReference = State(initialValue: decoded.reference)
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var sendEnabled: Bool {
        canSend && !preparingSubmission && !submissionInFlight && !composing
            && (!trimmed.isEmpty || hasReadyAttachments)
    }
    private var showsAttachments: Bool { hasAttachmentItems }
    private var editingEnabled: Bool { !readOnly && !preparingSubmission }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let contextPressure { contextPressureNotice(contextPressure) }
            if readOnly && !quietReadOnlyNotice { readOnlyNotice }
            else if !readOnly && readOnlyMessage != nil && !quietReadOnlyNotice { readOnlyNotice }
            inputCard
        }
        .background(AppTheme.canvas)
        // 只冻结草稿驱动的尺寸变化；spinner、聚焦描边等系统动画保持存活。
        .animation(nil, value: text)
        .sensoryFeedback(.impact(weight: .light), trigger: sendTick)
        .sensoryFeedback(.impact(weight: .light), trigger: stopTick)
        // 防抖落盘：继续输入会取消上一轮写入，停止输入 500ms 后才写一次。
        // 相比原先「逐字写 UserDefaults」，磁盘写入次数下降一个数量级。
        .task(id: persistedText) {
            guard let draftStore else { return }
            do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
            guard !Task.isCancelled, canPersistDraft() else { return }
            let result = draftStore.save(persistedText)
            if result.succeeded {
                onLocalWriteSuccess()
            } else {
                onPersistenceResult(result)
            }
        }
        .onChange(of: draftSync.token) { _, _ in applyDraftSync() }
        .onChange(of: insertion.token) { _, _ in applyInsertion() }
        .onChange(of: commandInsertion?.token) { _, _ in
            guard let next = pendingCommand else { return }
            pendingCommand = nil
            text = next
            caretOffset = (next as NSString).length
            if let draftStore, canPersistDraft() { report(draftStore.save(next)) }
        }
        .onDisappear {
            if let draftStore, canPersistDraft() { report(draftStore.save(persistedText)) }
        }
        .onChange(of: readOnly) { _, value in
            if value { composing = false }
        }
        .onChange(of: focused) { _, value in
            if !value {
                composing = false
                // 失焦立刻落盘：防抖窗口只有 500ms，但用户「打完就切走」很常见，
                // 这里补一次同步写入，保证进程被杀也不会丢草稿。
                if let draftStore, canPersistDraft() { report(draftStore.save(persistedText)) }
            }
        }
    }

    /// 外部改写输入框（清空 / 分支预填 / 失败回填）。token 是唯一的触发条件，
    /// 因此父视图不必把输入内容纳入自己的状态。
    private func applyDraftSync() {
        submissionInFlight = false
        if let expected = draftSync.onlyIfCurrent, persistedText != expected { return }
        if draftSync.onlyIfEmpty, !text.isEmpty || quoteReference != nil { return }
        let parsed = ChatQuote.splitDraft(draftSync.text)
        guard text != parsed.reply || quoteReference != parsed.reference else { return }
        text = parsed.reply
        quoteReference = parsed.reference
        quoteExpanded = false
        // 立即落盘：避免「已清空」与「防抖写盘」之间的窗口把旧草稿写回磁盘。
        if let draftStore, canPersistDraft() { report(draftStore.save(persistedText)) }
    }

    private func report(_ result: LocalStoreWriteResult) {
        if result.succeeded { onLocalWriteSuccess() }
        else { onPersistenceResult(result) }
    }

    /// Quoting updates a compact, removable preview. The transmitted quote
    /// remains in persistedText for recovery, but never enters UITextView.
    private func applyInsertion() {
        if let reference = insertion.quote {
            quoteReference = reference
            quoteExpanded = false
            if let draftStore, canPersistDraft() { report(draftStore.save(persistedText)) }
            focused = true
            return
        }
        guard !insertion.text.isEmpty else { return }
        let next = ChatComposerInsertionPlan.append(insertion.text, to: text)
        // Reuse the editor's document insertion path so the selection moves to
        // the end of the quote instead of staying at the old caret.
        pendingCommand = next
        commandInsertion = ChatDraftCommandInsertion(
            token: (commandInsertion?.token ?? 0) &+ 1, text: next)
        focused = true
    }

    /// 只读态不再整体消失，说明行固定 32pt，输入框保留为禁用态。
    private var readOnlyNotice: some View {
        HStack(spacing: 8) {
            Image(systemName: loading || preparingSubmission ? "clock" : "info.circle")
            Text(readOnlyMessage ?? (loading ? "正在读取会话…" : "此会话只读"))
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.top, 6)
    }

    private var commandSuggestions: [ChatSlashCommand.Suggestion] {
        guard !readOnly, !preparingSubmission, focused, !composing else { return [] }
        return ChatSlashCommand.menuSuggestions(for: text, caretUTF16Offset: caretOffset)
    }

    private func contextPressureNotice(_ pressure: ChatContextPressure) -> some View {
        Button {
            if pressure.severity == .critical {
                insertCommand(ChatSlashCommand.Suggestion(
                    command: "/compress", summary: "请求服务端压缩当前上下文",
                    insertion: "/compress "))
                focused = true
                onInsertCompressCommand()
            } else {
                onShowContextUsage()
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: pressure.severity == .critical
                      ? "exclamationmark.triangle.fill" : "gauge.with.dots.needle.50percent")
                Text(pressure.severity == .critical ? pressure.message : "上下文已使用 \(pressure.percent)%")
                    .font(.caption)
                    .lineLimit(pressure.severity == .critical ? nil : 1)
                    .fixedSize(horizontal: false, vertical: pressure.severity == .critical)
                Spacer(minLength: 4)
                Text(pressure.severity == .critical ? "压缩" : "查看")
                    .font(.caption.weight(.medium))
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .frame(minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(pressure.severity == .critical ? AppTheme.warning : Color.secondary)
        .padding(.horizontal, 16)
        .accessibilityLabel(pressure.message)
        .accessibilityHint(pressure.severity == .critical ? "在输入框插入压缩命令" : "查看上下文用量")
    }

    /// Compact, single-line-first conversation composer. The SAME UIKit
    /// editor remains mounted as it grows, preserving marked Chinese IME text
    /// and selection while the keyboard follows the system safe area.
    private var inputCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsAttachments, let attachments {
                attachments
                    .font(.footnote)
                    .padding(.horizontal, 12)
                    .padding(.top, 7)
                    .padding(.bottom, 4)
                Rectangle().fill(AppTheme.hairline).frame(height: 0.5)
                    .padding(.horizontal, 12)
            }
            if let quoteReference {
                HStack(alignment: .top, spacing: 9) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(AppTheme.accent).frame(width: 3)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("引用 \(quoteReference.author)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Button {
                            quoteExpanded.toggle()
                        } label: {
                            Text(quoteReference.preview)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                // An expanded quotation remains a preview;
                                // an unbounded quote can push the editor offscreen.
                                .lineLimit(quoteExpanded ? 8 : 2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(quoteExpanded ? "收起引用内容" : "展开引用内容")
                        .accessibilityValue(quoteExpanded ? "已展开" : "已折叠")
                        .accessibilityHint("展开最多八行预览，不会修改要发送的完整引用")
                    }
                    Button {
                        self.quoteReference = nil
                        quoteExpanded = false
                        if let draftStore, canPersistDraft() { report(draftStore.save(persistedText)) }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            // Keep the glyph compact but make the whole
                            // control safely tappable in the composer.
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .disabled(preparingSubmission)
                    .accessibilityLabel("移除引用")
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 2)
                .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: AppTheme.radiusQuote))
                .padding(.horizontal, 11)
                .padding(.top, 7)
            }
            if !commandSuggestions.isEmpty {
                slashCommandMenu
            }
            HStack(alignment: .bottom, spacing: 5) {
                ChatDraftEditor(text: $text, focused: $focused, editable: editingEnabled,
                                returnSends: returnSends, canSubmit: sendEnabled,
                                onSubmit: submit,
                                onComposition: { composing = $0 },
                                onSelectionChange: { offset in
                                    if caretOffset != offset { caretOffset = offset }
                                },
                                commandInsertion: commandInsertion)
                    .opacity(readOnly ? 0.6 : 1)
                    // Never ask a UIViewRepresentable for its unconstrained
                    // intrinsic height: it can inherit a previously expanded
                    // UITextView frame and leave a huge empty editor at rest.
                    .frame(maxWidth: .infinity, minHeight: 30, alignment: .center)
                    .padding(.vertical, 1)

            }
            .padding(.horizontal, 13)
            .padding(.top, 5)
            .padding(.bottom, 0)

            if ChatComposerActionPolicy.showsActionRail(readOnly: readOnly, running: running) {
                HStack(alignment: .center,
                       spacing: dynamicTypeSize.isAccessibilitySize ? 5 : 12) {
                    if !readOnly {
                        Group {
                            if let attachmentMenu { attachmentMenu }
                            else {
                                Button(action: onAttach) {
                                    Image(systemName: "plus")
                                        .font(.body.weight(.medium))
                                        .frame(width: 42, height: 42)
                                }
                                .accessibilityLabel("添加附件")
                            }
                        }
                        .frame(width: 44, height: 44)
                        // Keep the running-mode selector inside the existing 44pt
                        // action rail. Adding/removing an entire row at run start
                        // used to shift the editor and resize the transcript.
                        if running { sendModePicker }
                        Spacer(minLength: 0)
                        Button(action: onChooseModel) {
                            HStack(spacing: 4) {
                                Text(modelLabel)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .minimumScaleFactor(0.85)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            // Allow the model title to yield horizontal space to
                            // the fixed 44pt send/stop targets on narrow phones.
                            .frame(maxWidth: 114, minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .disabled(preparingSubmission)
                        .layoutPriority(-1)
                        .buttonStyle(.plain)
                        .accessibilityLabel("切换模型，当前\(modelLabel)")
                        .accessibilityHint("打开模型选择")
                        if ChatComposerActionPolicy.showsSend(
                            running: running, sendEnabled: sendEnabled,
                            hasReadyAttachments: hasReadyAttachments || preparingSubmission) {
                            actionButton(symbol: "arrow.up", enabled: sendEnabled,
                                         label: preparingSubmission ? "正在准备发送" : (running ? "发送（\(sendMode.label)）" : "发送消息"),
                                         hint: preparingSubmission ? "尚未提交消息，请等待附件准备完成" : ChatComposerFeedbackPolicy.sendHint(
                                            readOnly: readOnly, loading: loading,
                                            stopping: stopping, composing: composing,
                                            canSend: canSend,
                                            hasContent: !trimmed.isEmpty || hasReadyAttachments),
                                         busy: preparingSubmission, action: submit)
                        }
                        // Running without a draft: keep the inert 44pt send slot
                        // so Stop stays at the same x-position once typing begins.
                        if ChatComposerActionPolicy.reservesSendSlot(
                            running: running, sendEnabled: sendEnabled,
                            hasReadyAttachments: hasReadyAttachments || preparingSubmission) {
                            Color.clear.frame(width: AppTheme.minimumTouchSize,
                                              height: AppTheme.minimumTouchSize)
                                .accessibilityHidden(true)
                                .allowsHitTesting(false)
                        }
                    } else {
                        Spacer(minLength: 0)
                    }
                    if ChatComposerActionPolicy.showsStop(running: running) {
                        actionButton(symbol: "stop.fill", enabled: canStop && !stopping,
                                     label: stopping ? "正在停止" : (canStop ? "停止生成" : "等待连接后可停止"),
                                     hint: ChatComposerFeedbackPolicy.stopHint(
                                        stopping: stopping, canStop: canStop),
                                     busy: stopping) {
                            stopTick += 1
                            onStop()
                        }
                    }
                }
                .padding(.leading, 5)
                .padding(.trailing, 7)
                .padding(.bottom, 2)
            }
        }
        .background(AppTheme.surface,
                    in: RoundedRectangle(cornerRadius: AppTheme.radiusComposer, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: AppTheme.radiusComposer, style: .continuous)
                .strokeBorder(focused && !readOnly ? AppTheme.accent.opacity(0.26)
                              : AppTheme.hairline.opacity(0.6), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 5)
    }

    private var slashCommandMenu: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("命令")
                    .font(.caption.weight(.semibold))
                Spacer()
                Text("仅插入，不会自动执行")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 30)
            ForEach(commandSuggestions) { suggestion in
                Button {
                    insertCommand(suggestion)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(suggestion.command)
                            .font(.caption.monospaced().weight(.semibold))
                            .foregroundStyle(AppTheme.accent)
                            .frame(minWidth: 82, alignment: .leading)
                        Text(suggestion.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 12)
                .accessibilityLabel("\(suggestion.command)，\(suggestion.summary)")
                .accessibilityHint("插入到输入框，不自动发送")
            }
        }
        .background(AppTheme.surface,
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(AppTheme.hairline, lineWidth: 0.5)
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
    }

    private func insertCommand(_ suggestion: ChatSlashCommand.Suggestion) {
        let next = suggestion.insertion
        pendingCommand = next
        commandInsertion = ChatDraftCommandInsertion(
            token: (commandInsertion?.token ?? 0) &+ 1, text: next)
    }

    /// 运行中可主动切换发送方式。未选择时按顺序排队。
    private var sendModePicker: some View {
        Menu {
            ForEach(ChatSendMode.allCases) { mode in
                Button {
                    sendMode = mode
                } label: {
                    Label {
                        VStack(alignment: .leading) {
                            Text(mode.label)
                            Text(mode.hint).font(.caption2)
                        }
                    } icon: {
                        Image(systemName: mode == sendMode ? "checkmark" : mode.icon)
                    }
                }
            }
        } label: {
            Image(systemName: sendMode.icon)
                .font(.body.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(preparingSubmission)
        .accessibilityLabel("运行中发送方式，当前\(sendMode.label)")
        .accessibilityHint(sendMode.hint)
    }

    private func actionButton(symbol: String, enabled: Bool, label: String,
                              hint: String = "", busy: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if busy { ProgressView().controlSize(.small) }
                else {
                    Image(systemName: symbol)
                        // 发送 ↔ 停止是高频切换，硬切显得突兀。
                        .contentTransition(.symbolEffect(.replace))
                }
            }
                .font(symbol == "stop.fill" ? .footnote.weight(.semibold) : .headline)
                .foregroundStyle(enabled ? AppTheme.onAction : Color.secondary)
                .frame(width: 34, height: 34)
                .background(enabled ? AppTheme.action : AppTheme.softFill, in: Circle())
                .frame(width: AppTheme.minimumTouchSize, height: AppTheme.minimumTouchSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
        .accessibilityHint(hint)
    }

    private func submit() {
        guard sendEnabled else { return }
        submissionInFlight = true
        sendTick += 1
        onSend(persistedText)
    }
}
