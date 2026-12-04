import SwiftUI
import UIKit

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

private struct ChatDeliveryStatusLine: View {
    let delivery: ChatDeliveryState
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
        case .accepted: return "已提交，等待回复"
        case .unconfirmed: return canResend ? "结果未确认 · 可重试" : "尚未确认送达"
        }
    }

    private var spokenLabel: String {
        guard delivery == .unconfirmed && !canResend else { return title }
        return "尚未确认送达。同步状态操作在页面顶部提示条。"
    }
}

struct ChatStatusSnapshot: Equatable {
    var reasoning: String
    var running: Bool
    var notice: String?
    var activityTitle: String
    var activityInChrome = false
    var duplicatesToolRow: Bool {
        running && activityTitle.hasPrefix("正在执行 ")
    }
    var showsActivityLine: Bool { running && !duplicatesToolRow && !activityInChrome }
    var showsReasoning: Bool {
        !reasoning.isEmpty && !(running && duplicatesToolRow)
    }
    var isVisible: Bool { showsActivityLine || notice != nil || showsReasoning }
}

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
