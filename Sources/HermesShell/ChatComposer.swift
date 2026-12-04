import SwiftUI

struct ChatComposerDraftSync: Equatable {
    var token = 0
    var text = ""
    var onlyIfCurrent: String? = nil
    var onlyIfEmpty = false
}

struct ChatComposer: View {
    var draftSync = ChatComposerDraftSync()
    var insertion = ChatComposerInsertion()
    var draftStore: ChatDraftStore? = nil
    var canPersistDraft: () -> Bool = { true }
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
    let onSend: (String) -> Void
    let onStop: () -> Void
    let onAttach: () -> Void
    var attachments: AnyView? = nil
    var attachmentMenu: AnyView? = nil
    var readOnlyMessage: String? = nil
    var quietReadOnlyNotice = false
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
    @State private var submissionInFlight = false
    @State private var caretOffset = 0
    @State private var commandInsertion: ChatDraftCommandInsertion?
    @State private var pendingCommand: String?
    @AppStorage("chatReturnSends") private var returnSends = true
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
        .animation(nil, value: text)
        .sensoryFeedback(.impact(weight: .light), trigger: sendTick)
        .sensoryFeedback(.impact(weight: .light), trigger: stopTick)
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
                if let draftStore, canPersistDraft() { report(draftStore.save(persistedText)) }
            }
        }
    }

    private func applyDraftSync() {
        submissionInFlight = false
        if let expected = draftSync.onlyIfCurrent, persistedText != expected { return }
        if draftSync.onlyIfEmpty, !text.isEmpty || quoteReference != nil { return }
        let parsed = ChatQuote.splitDraft(draftSync.text)
        guard text != parsed.reply || quoteReference != parsed.reference else { return }
        text = parsed.reply
        quoteReference = parsed.reference
        quoteExpanded = false
        if let draftStore, canPersistDraft() { report(draftStore.save(persistedText)) }
    }

    private func report(_ result: LocalStoreWriteResult) {
        if result.succeeded { onLocalWriteSuccess() }
        else { onPersistenceResult(result) }
    }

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
        pendingCommand = next
        commandInsertion = ChatDraftCommandInsertion(
            token: (commandInsertion?.token ?? 0) &+ 1, text: next)
        focused = true
    }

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
