import SwiftUI
import UIKit

/// 消息行视图。折叠/展开状态由外层按稳定 id 持有。
struct ChatRowCell: View {
    let item: ChatRowItem
    var actionsEnabled: Bool = false
    /// 后端能力表：决定「分支」这类入口是可用、禁用还是根本不支持。
    var capabilities: BackendCapabilities = .gateway
    var baseURL: URL? = nil
    var sessionID: String = ""
    /// 附件预览该走哪种认证：网关实例没有 cookie，必须带 Bearer。
    var attachmentAuthorization: AttachmentAuthorization = .anonymous
    /// 纯图占位标记的账号作用域；空串时不做隐藏（保守）。
    var placeholderScope: String = ""
    /// 图片比例快照（会话内冻结）与其作用域。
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
    /// 消息内查找：渲染后文本的检索词，以及本行内第 N 个命中为当前项。
    var findQuery: String = ""
    var activeFindOrdinal: Int? = nil
    /// 投递未确认时的动作行接线；默认空实现，现有调用点不需要改动。
    var canResendPending: Bool = false
    var pendingBusy: Bool = false
    var onReconcilePending: (String) -> Void = { _ in }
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
                // 用户气泡的三态小字挂在气泡正下方；confirmed 时不产生任何额外节点。
                VStack(alignment: message.role == "user" ? .trailing : .leading, spacing: 4) {
                    ChatMessageRow(
                        message: message,
                        showsSender: item.row.showsSender,
                        isContinuation: item.row.isContinuation,
                        isStreaming: item.isStreaming,
                        onCopy: { onCopy($0, "已复制回复") },
                        actionsEnabled: actionsEnabled && message.sourceIndex != nil,
                        capabilities: capabilities,
                        showsTime: ChatPresentation.showsTimeLabel(for: item.row),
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
                        collapsed: collapsedBinding,
                        onCopyReply: { onCopyReply(message.id) },
                        findQuery: findQuery,
                        activeFindOrdinal: activeFindOrdinal
                    )
                    if message.role == "user", item.row.delivery != .confirmed {
                        ChatDeliveryStatusLine(delivery: item.row.delivery,
                                               canResend: canResendPending)
                    }
                    if message.role == "user", item.row.delivery == .unconfirmed {
                        deliveryActions(for: message)
                    }
                }
                // Continuations stay visually attached to their answer. Group
                // starts use the same measured top spacing as before, while
                // the row's bottom inset supplies the rest of the rhythm.
                .padding(.top, item.row.isContinuation
                         ? AppTheme.groupGap / 2
                         : CGFloat(ChatPresentation.topSpacing(for: item.row)))
            case .tools(let tools):
                ChatToolGroup(tools: tools, allowsRunning: item.toolsAreLive, copied: { onCopy($0, "已复制工具结果") },
                    expanded: toolsExpandedBinding,
                    expandedToolIDs: expandedToolIDsBinding)
                    .padding(.top, 2)
            case .process(let group):
                ChatProcessRow(group: group, allowsRunning: item.toolsAreLive,
                    expanded: processExpandedBinding,
                    toolsExpanded: toolsExpandedBinding,
                    expandedToolIDs: expandedToolIDsBinding,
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

    /// 旧发送记录在用户气泡下提供明确的同步、重试和隐藏动作。
    private func deliveryActions(for message: ChatMessage) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Button("同步状态") { onReconcilePending(message.id) }
                .font(.caption.weight(.medium))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .buttonStyle(.plain)
                .foregroundStyle(AppTheme.action)
                .accessibilityLabel("同步这条消息的发送状态")
                .disabled(pendingBusy)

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
                    ? "已确认这条消息未送达"
                    : "先同步发送状态，确认未送达后可重试")

            // The legacy action hides the local bubble and keeps unresolved evidence.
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

    // 派生 Binding：@Binding 的 wrappedValue 是值类型拷贝，必须整体写回才能落库。
    private var collapsedBinding: Binding<Bool> {
        Binding(get: { state.collapsed }, set: { newValue in
            var s = state; s.collapsed = newValue; state = s
        })
    }
    private var toolsExpandedBinding: Binding<Bool> {
        Binding(get: { state.toolsExpanded }, set: { newValue in
            var s = state; s.toolsExpanded = newValue; state = s
        })
    }
    private var processExpandedBinding: Binding<Bool> {
        Binding(get: { state.processExpanded }, set: { newValue in
            var s = state; s.processExpanded = newValue; state = s
        })
    }
    private var expandedToolIDsBinding: Binding<Set<String>> {
        Binding(get: { state.expandedToolIDs }, set: { newValue in
            var s = state; s.expandedToolIDs = newValue; state = s
        })
    }
}

/// 用户气泡下方的投递三态小字。动作行由 `ChatRowCell` 在 unconfirmed 时补在下方。
private struct ChatDeliveryStatusLine: View {
    let delivery: ChatDeliveryState
    /// 已确认未送达后才提示可重试。
    var canResend: Bool = false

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
        case .accepted: return "已受理"
        case .unconfirmed: return canResend ? "未送达 · 可重试" : "尚未确认送达"
        }
    }

    private var spokenLabel: String {
        guard delivery == .unconfirmed && !canResend else { return title }
        return "尚未确认送达。可同步发送状态。"
    }
}

/// Immutable footer input: model publications must not resize a hosted footer
/// behind UIKit's back while a user gesture owns the viewport.
/// 错误与只读提示改由聊天页顶部的钉住条承担，这里只留思考过程与活动行。
struct ChatStatusSnapshot: Equatable {
    var reasoning: String
    var running: Bool
    var notice: String?
    var activityTitle: String
    var activityInChrome = false
    /// A concrete tool already appears in its own process row; do not repeat its
    /// name in the footer. Generic reply progress stays visible while streaming.
    var duplicatesToolRow: Bool {
        running && activityTitle.hasPrefix("正在执行 ")
    }
    /// When a live tool row already shows progress, reasoning can remain in its
    /// own disclosure but the spinner line is redundant.
    var showsActivityLine: Bool { running && !duplicatesToolRow && !activityInChrome }
    var showsReasoning: Bool {
        !reasoning.isEmpty && !(running && duplicatesToolRow)
    }
    var isVisible: Bool { showsActivityLine || notice != nil || showsReasoning }
}

/// 底部状态区：思考过程、正在执行、提示。随消息一起滚动，不压住正文。
struct ChatStatusFooter: View {
    let state: ChatStatusSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if state.showsReasoning {
                ReasoningPanel(text: state.reasoning, running: state.running)
            }
            if state.showsActivityLine {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(state.activityTitle).font(.caption).foregroundStyle(.secondary)
                }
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
