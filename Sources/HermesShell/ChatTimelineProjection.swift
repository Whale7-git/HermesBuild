import Combine
import SwiftUI

@MainActor
final class ChatTimelineProjection: ObservableObject {
    private struct Source: Equatable {
        let messages: [ChatMessage]
        let tools: [ChatTool]
        let notices: [ChatNotice]
        let outboxMessages: [ChatMessage]
        let running: Bool
        let toolsAreLive: Bool
        let transcriptRevision: UInt64
        let transcriptStructureRevision: UInt64
        let transcriptStructureID: UUID?

        static func == (lhs: Source, rhs: Source) -> Bool {
            lhs.messages == rhs.messages && lhs.tools == rhs.tools
                && lhs.notices == rhs.notices && lhs.running == rhs.running
                && lhs.toolsAreLive == rhs.toolsAreLive
                && lhs.outboxMessages == rhs.outboxMessages
        }

        var streamingTailSnapshot: ChatStreamingTailSnapshot {
            ChatStreamingTailSnapshot(
                messages: messages, tools: tools, notices: notices,
                running: running, toolsAreLive: toolsAreLive,
                transcriptRevision: transcriptRevision,
                transcriptStructureRevision: transcriptStructureRevision,
                transcriptStructureID: transcriptStructureID)
        }
    }
    @Published private(set) var items: [ChatRowItem] = [] {
        didSet { itemsVersion &+= 1 }
    }
    private let itemsOwner = UUID()
    private var itemsVersion: UInt64 = 0
    private var itemsStructureVersion: UInt64 = 0
    private var changedItemID: String?
    private var changedItemIndex: Int?
    var itemsStamp: ChatTimelineItemsStamp {
        ChatTimelineItemsStamp(owner: itemsOwner, version: itemsVersion,
            structureVersion: itemsStructureVersion,
            changedItemID: changedItemID, changedItemIndex: changedItemIndex)
    }
    private var subscription: AnyCancellable?
    private var previousSource: Source?
    private var outboxOverlay = OutboxTimelineOverlay()
    private var itemIndexByID: [String: Int] = [:]
    private var toolRowByID: [String: String] = [:]
    private var toolIndicesByRowID: [String: [Int]] = [:]
    private var protectedLeadingTurnIDs = Set<String>()

    init(model: NativeChatModel) {
        subscription = model.$transcript.combineLatest(model.timelineRuntimePublisher)
            .sink { [weak self] transcript, runtime in
                guard let self else { return }
                let projectionSample = ChatPerformanceRecorder.shared.begin()
                defer {
                    ChatPerformanceRecorder.shared.finish(.timelineProjection, projectionSample)
                }
                let source = Source(messages: transcript.messages, tools: transcript.tools,
                       notices: transcript.notices,
                       outboxMessages: self.outboxOverlay.rows(outbox: runtime.outbox, transcript: transcript),
                       running: runtime.running && !transcript.terminal,
                       toolsAreLive: runtime.toolsAreLive && !transcript.terminal,
                       transcriptRevision: transcript.transcriptRevision,
                       transcriptStructureRevision: transcript.transcriptStructureRevision,
                       transcriptStructureID: transcript.transcriptStructureID)
                if let previous = self.previousSource {
                    if let updated = self.fastStreamingUpdate(from: previous, to: source) {
                        self.previousSource = source
                        self.publish(updated.items, changedItemID: updated.id,
                                     changedItemIndex: updated.index)
                        return
                    }
                    if source == previous {
                        self.previousSource = source
                        return
                    }
                    if let updated = self.fastToolUpdate(from: previous, to: source) {
                        self.previousSource = source
                        self.publish(updated.items, changedItemID: updated.id,
                                     changedItemIndex: updated.index)
                        return
                    }
                }
                self.previousSource = source
                let tail = source.running && source.messages.last?.role == "assistant"
                    ? source.messages.last?.id : nil
                let activeTools = source.toolsAreLive
                    ? ChatActivity.activeToolIDs(messages: source.messages, tools: source.tools) : []
                let userTurnIDs = source.messages.compactMap { message in
                    message.role == "user" ? message.id : nil
                }
                if let leading = userTurnIDs.first {
                    self.protectedLeadingTurnIDs.insert(leading)
                }
                var completed = Set(userTurnIDs.dropLast())
                if !source.running, let tail = userTurnIDs.last {
                    completed.insert(tail)
                }
                let foldable = completed.subtracting(self.protectedLeadingTurnIDs)
                var projected = ChatTimeline.build(
                    messages: source.messages, tools: source.tools,
                    notices: source.notices, running: source.running,
                    completeTurnIDs: foldable)
                    .map { row in
                        let toolsAreLive: Bool
                        if case .tools(let tools) = row.kind {
                            toolsAreLive = tools.contains { activeTools.contains($0.id) }
                        } else if case .process(let group) = row.kind {
                            toolsAreLive = group.tools.contains { activeTools.contains($0.id) }
                        } else { toolsAreLive = false }
                        return ChatRowItem(row: row, isStreaming: row.id == "m-\(tail ?? "")", toolsAreLive: toolsAreLive)
                    }
                projected += source.outboxMessages.map { message in
                    ChatRowItem(row: ChatRow(id: "m-\(message.id)", kind: .message(message),
                        showsSender: true, turnID: message.id, delivery: message.delivery),
                        isStreaming: false)
                }
                self.itemIndexByID = Dictionary(
                    projected.enumerated().map { ($0.element.id, $0.offset) },
                    uniquingKeysWith: { first, _ in first })
                var toolRows: [String: String] = [:]
                var toolIndices: [String: [Int]] = [:]
                let sourceIndices = Dictionary(source.tools.enumerated().map { ($0.element.id, $0.offset) },
                    uniquingKeysWith: { first, _ in first })
                var validOwnership = sourceIndices.count == source.tools.count
                for item in projected {
                    let rowTools: [ChatTool]
                    switch item.row.kind {
                    case .tools(let values): rowTools = values
                    case .process(let group): rowTools = group.tools
                    default: continue
                    }
                    for tool in rowTools {
                        guard toolRows[tool.id] == nil, let index = sourceIndices[tool.id] else {
                            validOwnership = false; continue
                        }
                        toolRows[tool.id] = item.id
                        toolIndices[item.id, default: []].append(index)
                    }
                }
                self.toolRowByID = validOwnership ? toolRows : [:]
                self.toolIndicesByRowID = validOwnership ? toolIndices : [:]
                self.publish(projected, structureChanged: true)
            }
    }

    private func publish(_ next: [ChatRowItem], structureChanged: Bool = false,
                         changedItemID: String? = nil,
                         changedItemIndex: Int? = nil) {
        if structureChanged { itemsStructureVersion &+= 1 }
        self.changedItemID = changedItemID
        self.changedItemIndex = changedItemIndex
        items = next
    }

    private func fastStreamingUpdate(from previous: Source,
                                     to next: Source) -> (items: [ChatRowItem], id: String, index: Int)? {
        guard previous.outboxMessages == next.outboxMessages,
              ChatStreamingTailProof.canReplaceTail(
                from: previous.streamingTailSnapshot,
                to: next.streamingTailSnapshot),
              let newLast = next.messages.last,
              let index = itemIndexByID["m-\(newLast.id)"],
              items.indices.contains(index),
              items[index].id == "m-\(newLast.id)" else {
            return nil
        }
        var updated = items
        updated[index] = updated[index].replacingMessage(newLast)
        return (updated, updated[index].id, index)
    }

    private func fastToolUpdate(from previous: Source,
                                to next: Source) -> (items: [ChatRowItem], id: String, index: Int)? {
        guard previous.messages == next.messages,
              previous.outboxMessages == next.outboxMessages,
              previous.notices == next.notices,
              previous.running == next.running,
              previous.toolsAreLive == next.toolsAreLive,
              previous.tools.count == next.tools.count,
              previous.tools.count > 0 else { return nil }
        var changedRows = Set<String>()
        for index in previous.tools.indices {
            let old = previous.tools[index], new = next.tools[index]
            guard old.id == new.id, old.afterMessageID == new.afterMessageID else {
                return nil
            }
            if old != new {
                guard let rowID = toolRowByID[old.id] else { return nil }
                changedRows.insert(rowID)
            }
        }
        guard changedRows.count == 1, let rowID = changedRows.first else { return nil }
        let activeTools = next.toolsAreLive
            ? ChatActivity.activeToolIDs(messages: next.messages, tools: next.tools) : []
        guard let indices = toolIndicesByRowID[rowID],
              indices.allSatisfy({ next.tools.indices.contains($0) }),
              let index = itemIndexByID[rowID] else { return nil }
        let replacement = indices.map { next.tools[$0] }
        guard let value = items[index].replacingTools(
            replacement,
            toolsAreLive: replacement.contains { activeTools.contains($0.id) }) else { return nil }
        var updated = items
        updated[index] = value
        return (updated, rowID, index)
    }
}

struct ChatTimelineRuntime: Equatable {
    let outbox: OutboxPresentation
    let running: Bool
    let toolsAreLive: Bool
}

extension NativeChatModel {
    var timelineRuntimePublisher: AnyPublisher<ChatTimelineRuntime, Never> {
        $streamActivity.combineLatest($observedRun, $messageOutbox, $suspended)
            .map { stream, run, outbox, suspended in
                let presentation = OutboxPresentation(outbox)
                let running = presentation.submissionInFlight || stream != .detached
                let uncertain = run.isUnknown || presentation.hasUnresolvedDelivery ||
                    (run.isActive && !running)
                return ChatTimelineRuntime(outbox: presentation, running: running,
                    toolsAreLive: running && stream == .streaming(connected: true) &&
                        !uncertain && !suspended)
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}
