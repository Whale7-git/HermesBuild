import SwiftUI
import UIKit
import Textual

struct ChatRowCell: View {
    let item: ChatRowItem
    var actionsEnabled: Bool = false
    var capabilities: BackendCapabilities = .gateway
    var baseURL: URL? = nil
    var sessionID: String = ""
    var attachmentAuthorization: AttachmentAuthorization = .anonymous
    var placeholderScope: String = ""
    var imageRatios: ImageRatioSnapshot = .empty
    var imageRatioScope: String = ""
    var onAction: (ChatMessage, Bool) -> Void = { _, _ in }
    var onCopyReply: (String) -> Void = { _ in }
    var onCopyProcess: (String) -> Void = { _ in }
    var onShareReply: (String) -> Void = { _ in }
    var onQuote: (ChatMessage) -> Void = { _ in }
    var onOpenReader: (ChatMessage) -> Void = { _ in }
    let onCopy: (String, String) -> Void
    @Binding var state: ChatCellState
    var findQuery: String = ""
    var activeFindOrdinal: Int? = nil
    var canResendPending: Bool = false
    var pendingMessageID: String? = nil
    var pendingBusy: Bool = false
    var onResendPending: (String) -> Void = { _ in }
    var onDiscardPending: (String) -> Void = { _ in }
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            switch item.row.kind {
            case .day(let day):
                DayDividerRow(label: ChatPresentation.dayLabel(day))
            case .time(let date):
                TimeDividerRow(label: ChatPresentation.timeLabel(date))
            case .message(let message):
                VStack(alignment: message.role == "user" ? .trailing : .leading, spacing: 4) {
                    ChatMessageRow(
                        message: message,
                        isStreaming: item.isStreaming,
                        onCopy: { onCopy($0, "已复制回复") },
                        actionsEnabled: actionsEnabled && message.sourceIndex != nil,
                        capabilities: capabilities,
                        showsCopy: ChatPresentation.showsCopy(for: item.row),
                        attachmentBaseURL: baseURL, attachmentSessionID: sessionID,
                        attachmentAuthorization: attachmentAuthorization,
                        placeholderScope: placeholderScope,
                        imageRatios: imageRatios, imageRatioScope: imageRatioScope,
                        onEdit: { onAction(message, false) },
                        onRegenerate: { onAction(message, true) },
                        onCopyProcess: { onCopyProcess(message.id) },
                        onShareReply: { onShareReply(message.id) },
                        onQuote: { onQuote(message) },
                        onOpenReader: { onOpenReader(message) },
                        collapsed: stateBinding(\.collapsed),
                        onCopyReply: { onCopyReply(message.id) },
                        findQuery: findQuery,
                        activeFindOrdinal: activeFindOrdinal
                    )
                    if message.role == "user", item.row.delivery != .confirmed {
                        ChatDeliveryStatusLine(delivery: item.row.delivery,
                                               canResend: canResendPending && pendingMessageID == message.id)
                    }
                    if message.role == "user", item.row.delivery == .unconfirmed,
                       pendingMessageID == message.id {
                        deliveryActions(for: message)
                    }
                }
                .padding(.top, item.row.isContinuation
                         ? AppTheme.groupGap / 2
                         : CGFloat(ChatPresentation.topSpacing(for: item.row)))
            case .tools(let tools):
                ChatToolGroup(tools: tools, allowsRunning: item.toolsAreLive,
                    copied: { onCopy($0, "已复制工具结果") },
                    expanded: stateBinding(\.toolsExpanded),
                    expandedToolIDs: stateBinding(\.expandedToolIDs))
                    .padding(.top, 2)
            case .process(let group):
                ChatProcessRow(group: group, allowsRunning: item.toolsAreLive,
                    expanded: stateBinding(\.processExpanded),
                    toolsExpanded: stateBinding(\.toolsExpanded),
                    expandedToolIDs: stateBinding(\.expandedToolIDs),
                    copied: { onCopy($0, "已复制工具结果") })
                    .padding(.top, 2)
            case .notice(let notice):
                ChatNoticeRow(notice: notice)
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, AppTheme.pagePadding)
        .padding(.bottom, item.row.isContinuation ? 7 : 10)
        .id(item.id)
    }

    private func deliveryActions(for message: ChatMessage) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Button("重试发送") { onResendPending(message.id) }
                .font(.caption.weight(.medium))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .buttonStyle(.plain)
                .foregroundStyle(AppTheme.action)
                .disabled(!canResendPending)
                .opacity(canResendPending ? 1 : 0.45)
                .accessibilityLabel("重试发送这条消息")
                .accessibilityHint(canResendPending
                    ? "服务端会按原提交标识返回原任务或受理新任务"
                    : "可在页面顶部同步发送状态，确认未送达后重试")

            Button("隐藏") { onDiscardPending(message.id) }
                .font(.caption.weight(.medium))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("隐藏本机的消息记录")
                .accessibilityHint("只从当前聊天界面隐藏，不会撤回消息")
                .disabled(pendingBusy)
        }
    }

    private func stateBinding<Value>(_ keyPath: WritableKeyPath<ChatCellState, Value>) -> Binding<Value> {
        Binding(get: { state[keyPath: keyPath] }, set: { newValue in
            var next = state
            next[keyPath: keyPath] = newValue
            state = next
        })
    }
}

private struct ChatDeliveryStatusLine: View {
    let delivery: ChatDeliveryState
    var canResend = false

    var body: some View {
        Text(title)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .accessibilityLabel(spokenLabel)
    }

    private var title: String {
        switch delivery {
        case .confirmed: return ""
        case .queued: return "已保存 · 等待发送"
        case .outboxUncertain: return "发送结果未确认 · 在待发送列表中处理"
        case .submitting: return "提交中…"
        case .accepted: return "已提交，等待回复"
        case .unconfirmed: return canResend ? "结果未确认 · 可重试" : "尚未确认送达"
        }
    }

    private var spokenLabel: String {
        guard delivery == .unconfirmed, !canResend else { return title }
        return "尚未确认送达。同步状态操作在页面顶部提示条。"
    }
}

struct ChatStatusFooter: View {
    let state: SessionPresentationState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if state.showsReasoning {
                ReasoningPanel(text: state.reasoning, running: state.showsProgress)
            }
            if let notice = state.notice {
                Text(notice).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, AppTheme.pagePadding)
        .padding(.vertical, 10)
    }
}

struct DayDividerRow: View {
    let label: String

    var body: some View {
        HStack(spacing: 10) {
            line
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize()
            line
        }
        .padding(.top, 18)
        .padding(.bottom, 2)
        .accessibilityElement(children: .combine)
    }

    private var line: some View {
        Rectangle().fill(AppTheme.hairline).frame(height: 1)
    }
}

struct TimeDividerRow: View {
    let label: String

    var body: some View {
        Text(label)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 2)
            .accessibilityLabel(label)
    }
}

struct ChatNoticeRow: View {
    let notice: ChatNotice

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
            Text(notice.message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .padding(.horizontal, 10)
        .background(AppTheme.hairline.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }

    private var icon: String {
        switch notice.kind {
        case .cancelled: return "xmark.circle"
        case .failed: return "exclamationmark.triangle"
        case .interrupted: return "hand.raised"
        case .workLimit: return "hourglass"
        case .stopped: return "stop.circle"
        }
    }

    private var tint: Color {
        switch notice.kind {
        case .cancelled, .stopped: return .secondary
        case .failed: return AppTheme.danger
        case .interrupted: return AppTheme.action
        case .workLimit: return .orange
        }
    }
}

struct ChatMessageRow: View {
    let message: ChatMessage
    let isStreaming: Bool
    let onCopy: (String) -> Void
    var actionsEnabled: Bool = false
    var capabilities: BackendCapabilities = .gateway
    var showsCopy = true
    var attachmentBaseURL: URL? = nil
    var attachmentSessionID: String = ""
    var attachmentAuthorization: AttachmentAuthorization = .anonymous
    var placeholderScope: String = ""
    var imageRatios: ImageRatioSnapshot = .empty
    var imageRatioScope: String = ""
    var onEdit: () -> Void = {}
    var onRegenerate: () -> Void = {}
    var onCopyProcess: () -> Void = {}
    var onShareReply: () -> Void = {}
    var onQuote: () -> Void = {}
    var onOpenReader: () -> Void = {}
    @Binding var collapsed: Bool
    var onCopyReply: () -> Void = {}
    var findQuery: String = ""
    var activeFindOrdinal: Int? = nil
    @State private var selectedMessageText: MessageSelectionText?
    @State private var internalNoticeExpanded = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorSchemeContrast) private var contrast

    private var isUser: Bool { message.role == "user" }
    private var backgroundBody: String? { ChatBackgroundEnvelope.userBody(message) }
    private var isInternalNotification: Bool { backgroundBody != nil }
    private var previewable: [String] { message.attachmentPaths }
    private var collapsible: Bool { !isStreaming && ChatPresentation.isCollapsible(message.content) }
    private var hidesAttachmentPlaceholder: Bool {
        guard isUser, !previewable.isEmpty, !placeholderScope.isEmpty,
              message.content == ChatAttachmentPlaceholder.systemText else { return false }
        if message.sourceIndex == nil, message.displayKind == "outbox_placeholder" { return true }
        return ChatAttachmentPlaceholder.hidesBody(
            messageID: message.id, content: message.content, role: message.role,
            attachmentCount: previewable.count,
            markedIDs: ChatAttachmentPlaceholderStore.shared.markedIDs(
                scope: placeholderScope, sessionID: attachmentSessionID))
    }
    private var visibleText: String {
        collapsed && !isStreaming ? ChatPresentation.collapsedPreview(message.content) : message.content
    }

    var body: some View {
        VStack(alignment: isUser ? .trailing : .leading, spacing: 8) {
            if message.displayKind == "local_unlinked_archive" {
                Label("本机保留 · 尚未与历史关联", systemImage: "doc.on.doc")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if isUser {
                if isInternalNotification {
                    internalNoticeBubble
                } else if !hidesAttachmentPlaceholder {
                    userBubble
                }
            } else { assistantBody }
            if !previewable.isEmpty, let attachmentBaseURL {
                attachmentStrip(baseURL: attachmentBaseURL)
            }
        }
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(isInternalNotification ? "后台通知" : (isUser ? "你的消息" : "Hermes 的回复"))
        .sheet(item: $selectedMessageText) { item in
            MessageTextSelectionSheet(text: item.text)
        }
    }

    private var canForkAtMessage: Bool { capabilities.canForkAtMessage }

    private var forkAtMessageHint: String {
        capabilities.unavailableHint(for: .forkAtMessage) ?? ""
    }

    @ViewBuilder
    private func attachmentStrip(baseURL: URL) -> some View {
        let strip = AttachmentStrip(paths: previewable, name: message.id,
                                    baseURL: baseURL, sessionID: attachmentSessionID,
                                    authorization: attachmentAuthorization,
                                    imageRatios: imageRatios, imageRatioScope: imageRatioScope)
        if hidesAttachmentPlaceholder {
            strip.contextMenu {
                Button("编辑并在分支发送", systemImage: "pencil", action: onEdit)
                    .disabled(!actionsEnabled || !canForkAtMessage)
                    .accessibilityHint(forkAtMessageHint)
                Button("复制", systemImage: "doc.on.doc") { copy() }
            }
        } else {
            strip
        }
    }

    private var internalNoticeBubble: some View {
        VStack(alignment: .trailing, spacing: 6) {
            Button { internalNoticeExpanded.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "info.circle")
                    Text(internalNoticeExpanded ? "收起后台消息" : "查看后台消息")
                    Image(systemName: internalNoticeExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(internalNoticeExpanded ? "收起后台消息" : "展开后台消息")
            .accessibilityValue(internalNoticeExpanded ? "已展开" : "已折叠")
            if internalNoticeExpanded {
                Text(backgroundBody ?? message.content)
                    .font(.footnote)
                    .textSelection(.enabled)
                    .padding(10)
                    .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 12))
                Button("复制后台原文", systemImage: "doc.on.doc") {
                    onCopy(message.content)
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: 320, alignment: .trailing)
    }

    private var userBubble: some View {
        Group {
            if findQuery.isEmpty {
                Text(message.content).textSelection(.enabled)
            } else {
                ChatFindPlainText(text: message.content, query: findQuery, activeOrdinal: activeFindOrdinal)
            }
        }
            .font(.body)
            .lineSpacing(3)
            .padding(.horizontal, 15)
            .padding(.vertical, 10)
            .background {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(AppTheme.userFill)
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(contrast == .increased ? AppTheme.hairline : Color.clear, lineWidth: 1)
                    }
            }
            .frame(maxWidth: 320, alignment: .trailing)
            .accessibilityLabel("你：\(message.content)")
            .contextMenu {
                Button("编辑并在分支发送", systemImage: "pencil", action: onEdit)
                    .disabled(!actionsEnabled || !canForkAtMessage)
                    .accessibilityHint(forkAtMessageHint)
                Button("复制", systemImage: "doc.on.doc") { copy() }
                Button("引用回复", systemImage: "quote.bubble") { onQuote() }
            }
    }

    @ViewBuilder
    private var assistantBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            NativeMarkdownView(text: visibleText, cacheable: !isStreaming,
                               findQuery: findQuery, activeFindOrdinal: activeFindOrdinal)
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)

            if ChatPresentation.replyActionsVisible(
                isStreaming: isStreaming, showsCopy: showsCopy,
                isCollapsible: collapsible) {
                replyActions
            }
        }
    }

    private var replyActions: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 6))
        return layout { replyActionButtons }
        .font(.caption)
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var replyActionButtons: some View {
        if showsCopy {
            Button(action: onCopyReply) {
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        Label("复制", systemImage: "square.on.square")
                            .frame(minHeight: 44)
                    } else {
                        Image(systemName: "square.on.square")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("复制本轮已加载的回复")
            .accessibilityHint("复制当前已加载的回复；不自动加载历史内容")
            Button(action: onQuote) {
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        Label("引用", systemImage: "quote.bubble")
                            .frame(minHeight: 44)
                    } else {
                        Image(systemName: "quote.bubble")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("引用回复")
            .accessibilityHint("将本条回复作为草稿引用，不立即发送")
        }
        if ChatReadingShortcutPolicy.showInline(
            text: message.content, isStreaming: isStreaming, showsCopy: showsCopy) {
            Button(action: onOpenReader) {
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        Label("阅读", systemImage: "text.page")
                            .frame(minHeight: AppTheme.minimumTouchSize)
                    } else {
                        Image(systemName: "text.page")
                            .frame(minWidth: AppTheme.minimumTouchSize,
                                   minHeight: AppTheme.minimumTouchSize)
                    }
                }
                .contentShape(Rectangle())
            }
            .accessibilityLabel("专注阅读这条长回复")
            .accessibilityHint("在独立阅读界面查看回答和章节目录")
        }
        Menu {
            Button("专注阅读", systemImage: "text.page", action: onOpenReader)
            Divider()
            if collapsible {
                Button(collapsed ? "展开摘要" : "收起全文",
                       systemImage: collapsed ? "chevron.down" : "chevron.up") {
                    collapsed.toggle()
                }
                Divider()
            }
            Button("选择本条原文", systemImage: "selection.pin.in.out") {
                selectedMessageText = MessageSelectionText(text: message.content)
            }
            Button("复制本条原文", systemImage: "doc.on.doc") { copy() }
            Button("复制本条为 Markdown", systemImage: "text.badge.checkmark") {
                copyMarkdown()
            }
            if showsCopy {
                Divider()
                Button("复制本轮已加载过程", systemImage: "text.page.badge.magnifyingglass") {
                    onCopyProcess()
                }
                Button("分享本轮已加载回复", systemImage: "square.and.arrow.up") {
                    onShareReply()
                }
                Divider()
                Button("在分支重新生成", systemImage: "arrow.clockwise", action: onRegenerate)
                    .disabled(!actionsEnabled || !canForkAtMessage)
                    .accessibilityHint(forkAtMessageHint)
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("本条回复的更多操作")
        .accessibilityHint("专注阅读、选择原文、复制本条或分享已加载的回复")
    }

    private func copy() {
        onCopy(message.content)

    }

    private func copyMarkdown() {
        onCopy(TranscriptExporter.markdown(for: message))
    }

}

private func chatFindHighlighted(_ content: AttributedString, query: String,
                                 activeOrdinal: Int?) -> AttributedString {
    guard !query.isEmpty else { return content }
    let plain = String(content.characters)
    guard !plain.isEmpty else { return content }
    let ranges = ChatFindHighlight.characterRanges(of: query, in: plain)
    guard !ranges.isEmpty else { return content }
    var result = content
    let total = result.characters.count
    for (ordinal, range) in ranges.enumerated() {
        let characters = result.characters
        guard range.lowerBound >= 0, range.upperBound <= total,
              range.lowerBound < range.upperBound,
              let lower = characters.index(characters.startIndex, offsetBy: range.lowerBound,
                                          limitedBy: characters.endIndex),
              let upper = characters.index(characters.startIndex, offsetBy: range.upperBound,
                                          limitedBy: characters.endIndex),
              lower < upper else { continue }
        result[lower..<upper].backgroundColor = ordinal == activeOrdinal
            ? AppTheme.accent.opacity(0.45)
            : AppTheme.accent.opacity(0.20)
        result[lower..<upper][TextualFindOccurrenceAttribute.self] = ordinal
    }
    return result
}

struct NativeMarkdownView: View, Equatable {
    let text: String
    let cacheable: Bool
    var findQuery: String = ""
    var activeFindOrdinal: Int? = nil
    @Environment(\.chatRenderState) private var rendering
    @ScaledMetric(relativeTo: .body) private var nativeParagraphSpacing: CGFloat = 11
    @StateObject private var selectionActivity = TextualSelectionActivity()
    @State private var mergeState: ParagraphMergeState
    @StateObject private var document: ChatMarkdownDocument
    @ObservedObject private var performance = ChatPerformanceRecorder.shared

    init(text: String, cacheable: Bool = true, findQuery: String = "", activeFindOrdinal: Int? = nil) {
        self.text = text
        self.cacheable = cacheable
        _mergeState = State(initialValue: ParagraphMergeState(finished: cacheable))
        self.findQuery = findQuery
        self.activeFindOrdinal = activeFindOrdinal
        _document = StateObject(wrappedValue: ChatMarkdownDocument(source: text, finished: cacheable))
    }

    static func == (left: Self, right: Self) -> Bool {
        left.text == right.text && left.cacheable == right.cacheable
            && left.findQuery == right.findQuery
            && left.activeFindOrdinal == right.activeFindOrdinal
    }

    var body: some View {
        let content = chatFindHighlighted(document.content, query: findQuery,
                                          activeOrdinal: activeFindOrdinal)
        StructuredText(attributedString: content, deferCodeHighlightingAfter: document.highlightAfter)
            .textual.listItemStyle(ChatNativeListItemStyle())
            .textual.paragraphStyle(ChatReadingParagraphStyle())
            .textual.headingStyle(ChatReadingHeadingStyle())
            .textual.codeBlockStyle(ChatCodeBlockStyle())
            .textual.structuredTextStyle(.gitHub)
            .textual.textSelection(.disabled)
            .environment(\.textualUsesNativeTextViews, true)
            .environment(\.textualNativeParagraphSpacing, nativeParagraphSpacing)
            .environment(\.textualBlockCoalescing, mergeState.enabled)
            .environment(\.textualSelectionActivity, Optional(selectionActivity))
            .environment(\.textualCodeTokenizationDuration, performance.durationSink(for: .highlight))
            .font(.body)
            .lineSpacing(4)
            .environment(\.openURL, OpenURLAction { url in
                guard ExternalLinkPolicy.canOpen(url.absoluteString) else { return .discarded }
                return .systemAction
            })
            .onAppear { document.appear(rendering: rendering) }
            .onChange(of: cacheable) { _, finished in
                mergeState.update(finished: finished, selecting: selectionActivity.isSelecting)
            }
            .onChange(of: selectionActivity.isSelecting) { _, selecting in
                mergeState.update(finished: cacheable, selecting: selecting)
            }
            .onDisappear {
                document.disappear()
            }
            .onChange(of: ChatMarkdownDocument.Request(source: text, finished: cacheable), initial: true) { _, request in
                document.update(source: request.source, finished: request.finished)
            }
    }

}

private struct ChatNativeListItemStyle: StructuredText.ListItemStyle {
    @ScaledMetric(relativeTo: .body) private var markerSpacing: CGFloat = 8

    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .top, spacing: markerSpacing) {
            configuration.marker
            configuration.block
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ChatReadingParagraphStyle: StructuredText.ParagraphStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .textual.lineSpacing(.fontScaled(0.22))
            .textual.blockSpacing(.fontScaled(top: 0, bottom: 0.65))
    }
}

private struct ChatReadingHeadingStyle: StructuredText.HeadingStyle {
    func makeBody(configuration: Configuration) -> some View {
        let scales: [CGFloat] = [1.55, 1.3, 1.15, 1.05, 1, 1]
        configuration.label
            .textual.fontScale(scales[min(6, max(1, configuration.headingLevel)) - 1])
            .fontWeight(.semibold)
            .textual.blockSpacing(.fontScaled(top: 0.9, bottom: 0.5))
    }
}

private struct ChatCodeBlockStyle: StructuredText.CodeBlockStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(languageLabel(configuration.languageHint))
                    .font(.system(.caption, design: .monospaced).weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 8)
                CodeCopyButton { configuration.codeBlock.copyToPasteboard() }
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(AppTheme.softFill)

            Rectangle().fill(AppTheme.hairline).frame(height: 0.5)

            Overflow {
                configuration.label
                    .textual.lineSpacing(.fontScaled(0.225))
                    .textual.fontScale(0.85)
                    .fixedSize(horizontal: false, vertical: true)
                    .monospaced()
                    .padding(14)
            }
        }
        .background(AppTheme.codeFill)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(AppTheme.hairline, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .textual.blockSpacing(.init(top: 8, bottom: 12))
    }

    private func languageLabel(_ hint: String?) -> String {
        let label = hint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return label.isEmpty ? "代码" : label
    }
}

struct ChatToolGroup: View {
    let tools: [ChatTool]
    var allowsRunning = false
    let copied: (String) -> Void
    @Binding var expanded: Bool
    @Binding var expandedToolIDs: Set<String>
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var running: Bool { allowsRunning && tools.contains { !$0.done && !$0.isError } }
    private var failed: Bool { tools.contains(where: \.isError) }
    private var unresolved: Bool { tools.contains { !$0.done && !$0.isError } }
    private var summaryItems: [ChatToolSummary.Item] {
        tools.map { ChatToolSummary.Item(name: $0.name, done: $0.done, isError: $0.isError) }
    }
    var body: some View {
        let items = summaryItems
        let title = ChatToolSummary.title(items, allowsRunning: allowsRunning)
        let summary = ChatToolSummary.summary(items, allowsRunning: allowsRunning)
        let status = ChatToolSummary.statusLine(items, allowsRunning: allowsRunning)
        let needsDetails = expanded || dynamicTypeSize.isAccessibilitySize
            || !status.isEmpty && (failed || !running)
        let detail = status.isEmpty ? summary
            : (summary.isEmpty ? status : "\(status) · \(summary)")
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: running ? "gearshape.2" : (failed ? "exclamationmark.circle" : (unresolved ? "questionmark.circle" : "checkmark.circle")))
                        .font(.footnote)
                        .foregroundStyle(running ? AppTheme.accent : (failed ? AppTheme.warning : (unresolved ? Color.secondary : AppTheme.success)))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(needsDetails || summary.isEmpty ? title : "\(title) · \(summary)")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(failed ? AppTheme.warning : Color.secondary)
                            .lineLimit(1)
                        if needsDetails && !detail.isEmpty {
                            Text(detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: expanded)
                }
                .contentShape(Rectangle())
                .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title)。\(expanded ? "收起" : "展开")详情")
            .accessibilityHint(detail)

            if expanded {
                VStack(spacing: 0) {
                    ForEach(Array(tools.enumerated()), id: \.element.id) { index, tool in
                        if index > 0 {
                            Rectangle().fill(AppTheme.hairline).frame(height: 1).padding(.vertical, 6)
                        }
                        ChatToolDetail(tool: tool, allowsRunning: allowsRunning, copied: copied, expanded: Binding(
                            get: { expandedToolIDs.contains(tool.id) },
                            set: { toggled in
                                var next = expandedToolIDs
                                if toggled { next.insert(tool.id) } else { next.remove(tool.id) }
                                expandedToolIDs = next
                            }
                        ))
                    }
                }
                .padding(.leading, 16)
                .padding(.bottom, 8)
                .overlay(alignment: .leading) {
                    Rectangle().fill(AppTheme.hairline)
                        .frame(width: 1)
                        .padding(.leading, 4)
                        .padding(.bottom, 8)
                        .allowsHitTesting(false)
                }
            }
        }
        .padding(.leading, 2)
        .padding(.trailing, 4)
        .accessibilityElement(children: .contain)
    }
}

struct ChatProcessRow: View {
    let group: ChatProcessGroup
    var allowsRunning = false
    @Binding var expanded: Bool
    @Binding var toolsExpanded: Bool
    @Binding var expandedToolIDs: Set<String>
    let copied: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var running: Bool {
        allowsRunning && group.tools.contains { !$0.done && !$0.isError }
    }
    private var failed: Bool { group.tools.contains(where: \.isError) }
    private var unresolved: Bool { group.tools.contains { !$0.done && !$0.isError } }
    private var executionItems: [ChatToolSummary.Item] {
        group.tools.map { .init(name: $0.name, done: $0.done, isError: $0.isError) }
    }
    var body: some View {
        let items = executionItems
        let title = ChatExecutionPresentation.title(
            messageCount: group.messages.count, toolItems: items, allowsRunning: allowsRunning)
        let subtitle = ChatExecutionPresentation.detail(
            messageCount: group.messages.count, toolItems: items, allowsRunning: allowsRunning)
        let status = ChatToolSummary.statusLine(items, allowsRunning: allowsRunning)
        let detail = status.isEmpty ? subtitle
            : (subtitle.isEmpty ? status : "\(status) · \(subtitle)")
        return VStack(alignment: .leading, spacing: 0) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 9) {
                    Image(systemName: running ? "ellipsis.bubble.fill"
                          : (failed ? "exclamationmark.circle.fill"
                             : (unresolved ? "questionmark.circle" : "checkmark.circle")))
                        .font(.footnote)
                        .foregroundStyle(running ? AppTheme.accent
                                         : (failed ? AppTheme.warning
                                            : (unresolved ? Color.secondary : AppTheme.success)))
                        .symbolEffect(.pulse, options: .repeating, isActive: running && !reduceMotion)
                        .contentTransition(.symbolEffect(.replace))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(running ? AppTheme.accent
                                             : (failed ? AppTheme.warning : Color.secondary))
                            .lineLimit(1)
                        if !detail.isEmpty
                           && (expanded || dynamicTypeSize.isAccessibilitySize
                               || failed || (!running && unresolved)) {
                            Text(detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: expanded)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title)。\(expanded ? "收起" : "展开")详情")
            .accessibilityHint("\(detail)。最终回答在下方")

            if expanded {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(group.messages) { message in
                        NativeMarkdownView(text: message.content, cacheable: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !group.tools.isEmpty {
                        ChatToolGroup(tools: group.tools, allowsRunning: allowsRunning,
                            copied: copied, expanded: $toolsExpanded,
                            expandedToolIDs: $expandedToolIDs)
                    }
                }
                .padding(.leading, 17)
                .padding(.top, 6)
                .padding(.bottom, 8)
            }
        }
        .padding(.leading, 2)
        .padding(.trailing, 4)
        .overlay(alignment: .bottom) {
            if expanded {
                Rectangle()
                    .fill(AppTheme.hairline)
                    .frame(height: 0.5)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

struct ChatToolDetail: View {
    let tool: ChatTool
    var allowsRunning = false
    let copied: (String) -> Void
    @Binding var expanded: Bool
    @State private var payload: ToolPayloadPresentation?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: tool.isError ? "xmark.circle" : (tool.done ? "checkmark.circle" : "clock"))
                        .font(.caption2)
                        .foregroundStyle(tool.isError ? Color.orange : Color.secondary)
                    Text(tool.name)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if tool.uncachedResultBytes != nil || tool.uncachedArgsBytes != nil {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .accessibilityLabel("本地未完整缓存")
                    }
                    if allowsRunning && !tool.done && !tool.isError {
                        ProgressView().controlSize(.mini)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: expanded)
                }
                .contentShape(Rectangle())
                .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(tool.name)，\(tool.isError ? "执行失败" : (tool.done ? "已完成" : (allowsRunning ? "执行中" : "状态未确认")))。\(expanded ? "收起" : "展开")详情")

            if expanded {
                if let omitted = tool.uncachedArgsBytes {
                    Text("工具参数未完整缓存（原始约 \(omitted) 字节）。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if !tool.args.isEmpty {
                    HStack {
                        sectionLabel("参数")
                        Spacer()
                        Button("复制") { copied(tool.args) }
                            .font(.caption2)
                            .buttonStyle(.plain)
                            .frame(minWidth: 44, minHeight: 44)
                            .accessibilityLabel(tool.uncachedArgsBytes == nil ? "复制工具参数" : "复制已缓存工具参数")
                    }
                    Text(String(tool.args.prefix(4000)))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .lineLimit(8)
                    Button(tool.uncachedArgsBytes == nil ? "查看完整参数" : "查看已缓存参数") {
                        payload = ToolPayloadPresentation(title: tool.name + " · 参数",
                            text: tool.args, omittedBytes: tool.uncachedArgsBytes)
                    }
                    .font(.caption).buttonStyle(.plain).foregroundStyle(AppTheme.accent)
                    .frame(minHeight: 44, alignment: .leading)
                }
                if let omitted = tool.uncachedResultBytes {
                    Text("本地没有完整缓存这项工具结果（原始约 \(omitted) 字节）。请联网刷新历史，重新加载这一项。")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                if !tool.result.isEmpty {
                    HStack {
                        sectionLabel("结果")
                        Spacer()
                        Button { copied(tool.result) } label: {
                            Label("复制", systemImage: "doc.on.doc")
                                .font(.caption2)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(tool.uncachedResultBytes == nil ? "复制工具结果" : "复制已缓存工具结果")
                    }
                    Text(String(tool.result.prefix(16000)))
                        .font(.system(.caption, design: .monospaced))
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .lineLimit(20)
                    Button(tool.uncachedResultBytes == nil ? "查看完整结果" : "查看已缓存结果") {
                        payload = ToolPayloadPresentation(title: tool.name + " · 结果",
                            text: tool.result, omittedBytes: tool.uncachedResultBytes)
                    }
                        .font(.caption)
                        .buttonStyle(.plain)
                        .foregroundStyle(AppTheme.accent)
                        .frame(minHeight: 44, alignment: .leading)
                } else if tool.done && tool.uncachedResultBytes == nil {
                    Text("执行结束；此接口未返回结果正文。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
        .sheet(item: $payload) { snapshot in
            ToolPayloadReader(snapshot: snapshot, copied: copied)
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
    }
}
