import Combine
import SwiftUI

enum ChatPanel: Identifiable {
    case models, usage, queue, navigation, task, info
    case attachments(Int)
    case reader(ChatMessage)
    case share(SharedTemporaryFile)
    var id: String {
        switch self {
        case .models: return "models"
        case .usage: return "usage"
        case .queue: return "queue"
        case .navigation: return "navigation"
        case .task: return "task"
        case .info: return "info"
        case .attachments(let filter): return "attachments-\(filter)"
        case .reader(let message): return "reader-\(message.id)"
        case .share(let file): return "share-\(file.id)"
        }
    }
}

enum ChatPanelAction {
    case settings, newSession, find, select(SessionSummary), locateTool(String), export(fullHistory: Bool)
    case locateMessage(String), latestMessage
}

@MainActor
final class ChatNavigationModel: ObservableObject {
    @Published private(set) var panel: ChatPanel?
    private var isDismissing = false
    private var pending: ChatPanel?
    private var actionAfterDismissal: ChatPanelAction?

    var binding: Binding<ChatPanel?> {
        Binding(get: { self.panel }, set: { self.dismissIfPresented($0) })
    }

    func show(_ next: ChatPanel) {
        if isDismissing {
            pending = next
            actionAfterDismissal = nil
            return
        }
        guard panel?.id != next.id else { return }
        if panel == nil {
            panel = next
        } else {
            pending = next
            dismissPresented()
        }
    }

    func dismiss(then action: ChatPanelAction) -> ChatPanelAction? {
        pending = nil
        if panel != nil {
            actionAfterDismissal = action
            dismissPresented()
            return nil
        }
        if isDismissing {
            actionAfterDismissal = action
            return nil
        }
        actionAfterDismissal = nil
        return action
    }

    func dismiss() {
        pending = nil
        actionAfterDismissal = nil
        if panel != nil {
            dismissPresented()
        }
    }

    func reset() {
        panel = nil
        pending = nil
        actionAfterDismissal = nil
        isDismissing = false
    }

    private func dismissIfPresented(_ next: ChatPanel?) {
        guard let next else {
            if panel != nil { dismissPresented() }
            return
        }
        show(next)
    }

    private func dismissPresented() {
        isDismissing = true
        panel = nil
    }

    func panelDidDismiss() -> ChatPanelAction? {
        isDismissing = false
        if let next = pending {
            pending = nil
            panel = next
            return nil
        }
        guard let action = actionAfterDismissal else { return nil }
        actionAfterDismissal = nil
        return action
    }
}

struct ChatTaskPanel: View {
    @ObservedObject var model: NativeChatModel
    let onQueue: () -> Void
    let onLocateTool: (String) -> Void
    @State private var toolFilter: ChatTaskToolFilter = .all
    @State private var toolQuery = ""
    @State private var visibleToolLimit = 40
    @State private var toolSnapshot = ChatTaskToolInspector.Snapshot()
    @State private var matchingTools: [ChatTaskToolInspector.Row] = []
    @State private var projectedStructureID: UUID?
    @State private var projectedLive: Bool?
    @Environment(\.dismiss) private var dismiss
    private var queue: ChatQueueStatus { ChatQueueStatus(turns: model.queuedTurns) }

    var body: some View {
        let counts = toolSnapshot.counts
        let matching = matchingTools
        let visible = matching.prefix(visibleToolLimit)
        let presentation = model.presentationState
        NavigationStack {
            List {
                Section("当前会话") {
                    Label(presentation.title,
                          systemImage: presentation.showsProgress ? "waveform"
                          : (presentation.showsWarning ? "exclamationmark.circle" : "bubble.left"))
                    if model.pendingApproval != nil {
                        Label("需要你确认后继续；请回聊天页处理审批。", systemImage: "hand.raised")
                            .foregroundStyle(AppTheme.warning)
                        Button("返回聊天处理审批") { dismiss() }
                    }
                    if model.pendingClarify != nil {
                        Label("需要你补充信息后继续。", systemImage: "questionmark.bubble")
                            .foregroundStyle(AppTheme.warning)
                        Button("返回聊天补充信息") { dismiss() }
                    }
                    if presentation.hasError, let error = model.error {
                        Text(error).font(.footnote).foregroundStyle(AppTheme.warning).textSelection(.enabled)
                    }
                    if let notice = presentation.notice {
                        Text(notice).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("消息与恢复") {
                    Button(action: onQueue) {
                        Label(queue.isEmpty ? "消息队列为空" : queue.summary,
                              systemImage: "text.line.first.and.arrowtriangle.forward")
                    }
                    Text("断开连接不代表回复已停止。发送结果不明确时先同步，不会自动重发。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    HStack(spacing: 8) {
                        Text("总计 \(counts.total)")
                        Spacer(minLength: 0)
                        Text("完成 \(counts.finished)")
                        Text("失败 \(counts.failed)")
                            .foregroundStyle(counts.failed > 0 ? AppTheme.warning : Color.secondary)
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    if counts.active > 0 || counts.unresolved > 0 {
                        Text("执行中 \(counts.active) · 状态未确认 \(counts.unresolved)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("工具状态", selection: $toolFilter) {
                        ForEach(ChatTaskToolFilter.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("搜索工具名称或 ID", text: $toolQuery)
                            .font(.subheadline)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        if !toolQuery.isEmpty {
                            Button { toolQuery = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清除工具搜索")
                        }
                    }
                    if matching.isEmpty {
                        Text(toolSnapshot.rows.isEmpty ? "当前没有可关联的工具记录" : "没有符合筛选条件的工具")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("显示 \(visible.count) / \(matching.count) 条 · 最新在前")
                            .font(.caption).foregroundStyle(.secondary)
                        ForEach(visible) { tool in
                            Button { onLocateTool(tool.id) } label: {
                                let statusTitle: String = tool.status == .failed ? "执行失败" :
                                    (tool.status == .finished ? "已完成" :
                                    (tool.status == .active ? "执行中" : "状态未确认"))
                                let statusIcon: String = tool.status == .failed ? "exclamationmark.circle" :
                                    (tool.status == .finished ? "checkmark.circle" : "clock")
                                let statusColor: Color = tool.status == .failed ? AppTheme.warning : .secondary
                                HStack(alignment: .top, spacing: 10) {
                                    Image(systemName: statusIcon)
                                        .foregroundStyle(statusColor)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(tool.name).font(.subheadline).foregroundStyle(.primary)
                                        Text(statusTitle).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 4)
                                    Image(systemName: "arrow.up.right")
                                        .font(.caption).foregroundStyle(.tertiary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("跳转到聊天中对应的工具过程并展开")
                        }
                        if visible.count < matching.count {
                            Button("显示更早的 \(min(40, matching.count - visible.count)) 条") {
                                visibleToolLimit += 40
                            }
                            .frame(minHeight: 44)
                        }
                    }
                } header: { Text("本轮工具") }
                  footer: {
                    Text("搜索覆盖当前已加载的本轮工具。点击可定位原始工具记录；完整参数和结果可在详情内搜索。")
                }
            }
            .scrollContentBackground(.hidden).background(AppTheme.canvas)
            .onReceive(model.$transcript.combineLatest(model.timelineRuntimePublisher)) { values in
                let (transcript, runtime) = values
                let live = runtime.toolsAreLive && !transcript.terminal
                if let identity = transcript.transcriptStructureID,
                   identity == projectedStructureID, live == projectedLive { return }
                projectedStructureID = transcript.transcriptStructureID
                projectedLive = live
                let snapshot = ChatTaskToolInspector.snapshot(messages: transcript.messages,
                    tools: transcript.tools, live: live)
                if snapshot != toolSnapshot {
                    toolSnapshot = snapshot
                    matchingTools = snapshot.matching(filter: toolFilter, query: toolQuery)
                }
            }
            .onChange(of: toolFilter) { _, _ in updateToolFilter() }
            .onChange(of: toolQuery) { _, _ in updateToolFilter() }
            .navigationTitle("任务与消息队列").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            } }
        }
    }
    private func updateToolFilter() {
        visibleToolLimit = 40
        matchingTools = toolSnapshot.matching(filter: toolFilter, query: toolQuery)
    }
}

struct ChatConversationInfo: View {
    @ObservedObject var model: NativeChatModel
    let title: String
    let instance: String
    let modelLabel: String
    let baseURL: URL
    let sessionID: String
    let scope: String
    var authorization: AttachmentAuthorization = .anonymous
    let ratios: ImageRatioSnapshot
    let canExportFullHistory: Bool
    let onPanel: (ChatPanel) -> Void
    let onFind: () -> Void
    let onExport: (Bool) -> Void
    @State private var catalog: [AttachmentCatalog.Entry] = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(title).font(.title2.weight(.semibold))
                        Text("\(instance) · \(modelLabel)").font(.caption).foregroundStyle(.secondary)
                    }.padding(.vertical, 8)
                }
                Section {
                    if let entry = catalog.first {
                        AttachmentStrip(paths: Array(entry.paths.prefix(4)), name: "info-\(entry.id)",
                            baseURL: baseURL, sessionID: sessionID, authorization: authorization,
                            imageRatios: ratios, imageRatioScope: scope)
                    }
                    Button { onPanel(.attachments(1)) } label: { Label("图片", systemImage: "photo.on.rectangle") }
                    Button { onPanel(.attachments(2)) } label: { Label("文件", systemImage: "doc") }
                    Button { onPanel(.attachments(0)) } label: { Label("所有会话附件", systemImage: "paperclip") }
                } header: { Text("图片与文件") }
                  footer: { Text("仅展示已载入历史中的附件；附件页可主动加载更早记录并定位到原消息。") }
                Section("浏览") {
                    Button(action: onFind) { Label("在当前会话查找", systemImage: "magnifyingglass") }
                    Button { onPanel(.navigation) } label: { Label("消息导航", systemImage: "list.bullet.rectangle") }
                        .disabled(model.transcript.messages.allSatisfy { $0.role != "user" })
                    Button { onPanel(.usage) } label: { Label("上下文与用量", systemImage: "chart.bar") }
                    Button { onPanel(.task) } label: { Label("任务与消息队列", systemImage: "waveform") }
                }
                Section {
                    Button { onExport(false) } label: { Label("导出已加载内容", systemImage: "square.and.arrow.up") }
                        .disabled(model.transcript.messages.isEmpty)
                    Button { onExport(true) } label: { Label("获取完整历史后导出", systemImage: "clock.arrow.circlepath") }
                        .disabled(model.transcript.messages.isEmpty || !canExportFullHistory)
                    if !canExportFullHistory {
                        Text("回复中、同步中或离线时仍可导出已加载内容。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } header: { Text("导出") }
            }
            .scrollContentBackground(.hidden).background(AppTheme.canvas)
            .navigationTitle("会话资料").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .onAppear { refreshCatalog() }
            .onChange(of: model.olderOffset) { _, _ in refreshCatalog() }
            .onChange(of: model.transcript.messages.count) { _, _ in refreshCatalog() }
        }
    }
    private func refreshCatalog() { catalog = AttachmentCatalog.entries(model.transcript.messages) }
}
