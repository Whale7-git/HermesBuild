import Foundation

struct ChatRow: Identifiable, Equatable {
    enum Kind: Equatable {
        case day(Date)
        case time(Date)
        case message(ChatMessage)
        case tools([ChatTool])
        case process(ChatProcessGroup)
        case notice(ChatNotice)
    }
    var id: String
    var kind: Kind
    var showsSender: Bool = false
    var isContinuation: Bool = false
    var showsCopy: Bool = false
    var turnID: String? = nil
    var delivery: ChatDeliveryState = .confirmed

    static func == (lhs: ChatRow, rhs: ChatRow) -> Bool {
        lhs.id == rhs.id && lhs.kind == rhs.kind
            && lhs.showsCopy == rhs.showsCopy && lhs.delivery == rhs.delivery
    }
}

struct ChatTimelineItemsStamp: Equatable {
    let owner: UUID
    let version: UInt64
    var structureVersion: UInt64 = 0
    var changedItemID: String? = nil
    var changedItemIndex: Int? = nil
}

enum ChatTimelineItemsEquality {
    static func equal(_ lhs: [ChatRowItem], stamp lhsStamp: ChatTimelineItemsStamp?,
                      _ rhs: [ChatRowItem], stamp rhsStamp: ChatTimelineItemsStamp?) -> Bool {
        if let lhsStamp, let rhsStamp, lhsStamp == rhsStamp { return true }
        if let lhsStamp, let rhsStamp, lhsStamp.owner == rhsStamp.owner {
            return false // the same projection has issued a new array
        }
        return lhs == rhs
    }
}

struct ChatRowItem: Identifiable, Equatable {
    let row: ChatRow
    let isStreaming: Bool
    var toolsAreLive = false
    var id: String { row.id }
    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.row == rhs.row,
              lhs.row.showsSender == rhs.row.showsSender,
              lhs.row.isContinuation == rhs.row.isContinuation,
              lhs.row.turnID == rhs.row.turnID else { return false }
        guard case .message = lhs.row.kind else { return lhs.toolsAreLive == rhs.toolsAreLive }
        return lhs.isStreaming == rhs.isStreaming
    }

    func replacingMessage(_ message: ChatMessage) -> Self {
        guard case .message(let current) = row.kind, current.id == message.id else {
            return self
        }
        var nextRow = row
        nextRow.kind = .message(message)
        nextRow.delivery = message.delivery
        return ChatRowItem(row: nextRow, isStreaming: isStreaming,
                           toolsAreLive: toolsAreLive)
    }

    func replacingTools(_ tools: [ChatTool], allTools: [ChatTool]? = nil,
                        toolsAreLive: Bool? = nil) -> Self? {
        var nextRow = row
        switch row.kind {
        case .tools:
            nextRow.kind = .tools(tools)
        case .process(let group):
            let anchors = Set(group.messages.map(\.id))
            nextRow.kind = .process(ChatProcessGroup(
                messages: group.messages,
                tools: (allTools ?? tools).filter { tool in
                    tool.afterMessageID.map(anchors.contains) == true
                }))
        default:
            return nil
        }
        return ChatRowItem(row: nextRow, isStreaming: isStreaming,
                           toolsAreLive: toolsAreLive ?? self.toolsAreLive)
    }
}

struct ChatProcessGroup: Equatable {
    let messages: [ChatMessage]
    let tools: [ChatTool]
}

enum ChatProcessPlan {
    struct Result: Equatable {
        let groupsByAnchor: [String: ChatProcessGroup]
        let foldedMessageIDs: Set<String>
    }

    static func make(messages: [ChatMessage], tools: [ChatTool], running: Bool = false,
                     completeTurnIDs: Set<String> = [],
                     toolsByAnchor: [String: [ChatTool]]? = nil,
                     turnIDs suppliedTurnIDs: [String: String]? = nil,
                     visibleMessages suppliedVisible: [ChatMessage]? = nil) -> Result {
        let visible = suppliedVisible ?? messages.filter { message in
            message.role != "assistant" || !message.attachmentPaths.isEmpty
                || ChatRenderableText.hasVisibleContent(message.content)
        }
        let turnIDs = suppliedTurnIDs ?? ChatTimeline.turnIDs(for: messages)
        let resolvedTools = toolsByAnchor ?? Dictionary(
            grouping: tools.compactMap { tool -> (String, ChatTool)? in
                guard let anchor = tool.afterMessageID else { return nil }
                return (anchor, tool)
            }, by: \.0).mapValues { $0.map(\.1) }
        let userTurnIDs = Set(visible.compactMap { message in
            message.role == "user" ? turnIDs[message.id] : nil
        })
        var lastAssistantByTurn: [String: String] = [:]
        for message in visible where message.role == "assistant" {
            if let turn = turnIDs[message.id] { lastAssistantByTurn[turn] = message.id }
        }
        let completedTurns = completeTurnIDs.intersection(userTurnIDs)

        var groupsByAnchor: [String: ChatProcessGroup] = [:]
        var foldedMessageIDs = Set<String>()
        var currentMessages: [ChatMessage] = []
        var currentTurn: String?
        func flushGroup() {
            guard let first = currentMessages.first, currentTurn != nil else {
                currentMessages = []
                currentTurn = nil
                return
            }
            let ids = Set(currentMessages.map(\.id))
            groupsByAnchor[first.id] = ChatProcessGroup(
                messages: currentMessages,
                tools: currentMessages.flatMap { resolvedTools[$0.id] ?? [] })
            foldedMessageIDs.formUnion(ids)
            currentMessages = []
            currentTurn = nil
        }
        for message in visible {
            let turn = turnIDs[message.id]
            let liveFold = running && turn == turnIDs[visible.last?.id ?? ""]
            let foldable = message.role == "assistant"
                && message.attachmentPaths.isEmpty
                && turn.map {
                    userTurnIDs.contains($0)
                        && (completedTurns.contains($0) || liveFold)
                        && lastAssistantByTurn[$0] != message.id
                } == true
            if foldable, let turn {
                if currentTurn != turn { flushGroup() }
                currentTurn = turn
                currentMessages.append(message)
            } else {
                flushGroup()
            }
        }
        flushGroup()

        var resolvedAnchorByToolID: [String: String] = [:]
        for (anchor, group) in toolsByAnchor ?? resolvedTools {
            for tool in group where resolvedAnchorByToolID[tool.id] == nil {
                resolvedAnchorByToolID[tool.id] = anchor
            }
        }
        let eligibleTurnIDs = completedTurns.union(
            running ? Set([turnIDs[visible.last?.id ?? ""]].compactMap { $0 }) : [])
        var toolsByTurn: [String: [ChatTool]] = [:]
        for tool in tools {
            guard let anchor = resolvedAnchorByToolID[tool.id],
                  let turnID = turnIDs[anchor], eligibleTurnIDs.contains(turnID) else { continue }
            toolsByTurn[turnID, default: []].append(tool)
        }
        var firstAssistantByTurn: [String: String] = [:]
        var firstGroupByTurn: [String: String] = [:]
        for message in visible {
            guard let turnID = turnIDs[message.id], eligibleTurnIDs.contains(turnID) else { continue }
            if message.role == "assistant", firstAssistantByTurn[turnID] == nil {
                firstAssistantByTurn[turnID] = message.id
            }
            if groupsByAnchor[message.id] != nil, firstGroupByTurn[turnID] == nil {
                firstGroupByTurn[turnID] = message.id
            }
        }
        for turnID in eligibleTurnIDs {
            let turnTools = toolsByTurn[turnID] ?? []
            if let anchor = firstGroupByTurn[turnID], let existing = groupsByAnchor[anchor] {
                groupsByAnchor[anchor] = ChatProcessGroup(messages: existing.messages,
                                                         tools: turnTools)
            } else if !turnTools.isEmpty, let anchor = firstAssistantByTurn[turnID] {
                groupsByAnchor[anchor] = ChatProcessGroup(messages: [], tools: turnTools)
            }
        }
        return Result(groupsByAnchor: groupsByAnchor,
                      foldedMessageIDs: foldedMessageIDs)
    }
}

enum ChatTaskToolFilter: String, CaseIterable, Identifiable {
    case all, failed, active, unresolved
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "全部"
        case .failed: return "失败"
        case .active: return "执行中"
        case .unresolved: return "未确认"
        }
    }
}

enum ChatTaskToolInspector {
    struct Counts: Equatable {
        let total: Int
        let finished: Int
        let failed: Int
        let active: Int
        let unresolved: Int
    }

    enum RowStatus: Equatable {
        case finished, failed, active, unresolved
    }
    struct Row: Identifiable, Equatable {
        let id: String
        let name: String
        let status: RowStatus
    }
    struct Snapshot: Equatable {
        var rows: [Row] = []
        var counts: Counts = Counts(total: 0, finished: 0, failed: 0, active: 0, unresolved: 0)

        func matching(filter: ChatTaskToolFilter, query: String) -> [Row] {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard term.utf16.count <= 512 else { return [] }
            return rows.filter { row in
                let matchesStatus: Bool
                switch filter {
                case .all: matchesStatus = true
                case .failed: matchesStatus = row.status == .failed
                case .active: matchesStatus = row.status == .active
                case .unresolved: matchesStatus = row.status == .unresolved
                }
                return matchesStatus && (term.isEmpty ||
                    row.name.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil ||
                    row.id.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil)
            }
        }
    }

    static func snapshot(messages: [ChatMessage], tools: [ChatTool], live: Bool) -> Snapshot {
        let current = currentTurn(messages: messages, tools: tools)
        var finished = 0, failed = 0, active = 0, unresolved = 0
        let rows = current.reversed().map { tool -> Row in
            let status: RowStatus
            if tool.isError { failed += 1; status = .failed }
            else if tool.done { finished += 1; status = .finished }
            else if live { active += 1; status = .active }
            else { unresolved += 1; status = .unresolved }
            return Row(id: tool.id, name: tool.name, status: status)
        }
        return Snapshot(rows: rows, counts: Counts(total: rows.count,
            finished: finished, failed: failed, active: active, unresolved: unresolved))
    }

    static func currentTurn(messages: [ChatMessage], tools: [ChatTool]) -> [ChatTool] {
        let start = messages.lastIndex(where: { $0.role == "user" }) ?? messages.startIndex
        let anchors = Set(messages[start...].map(\.id))
        return tools.filter { tool in
            tool.afterMessageID.map(anchors.contains) == true
        }
    }

    static func counts(_ tools: [ChatTool], activeIDs: Set<String>, running: Bool) -> Counts {
        var finished = 0, failed = 0, active = 0, unresolved = 0
        for tool in tools {
            if tool.isError { failed += 1 }
            else if tool.done { finished += 1 }
            else if running && activeIDs.contains(tool.id) { active += 1 }
            else { unresolved += 1 }
        }
        return Counts(total: tools.count, finished: finished, failed: failed,
                      active: active, unresolved: unresolved)
    }

    static func filtered(_ tools: [ChatTool], by filter: ChatTaskToolFilter,
                         activeIDs: Set<String>, running: Bool) -> [ChatTool] {
        tools.filter { tool in
            switch filter {
            case .all: return true
            case .failed: return tool.isError
            case .active: return !tool.done && !tool.isError && running && activeIDs.contains(tool.id)
            case .unresolved: return !tool.done && !tool.isError
                && (!running || !activeIDs.contains(tool.id))
            }
        }
    }

    static func matching(_ tools: [ChatTool], query: String) -> [ChatTool] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return tools }
        guard term.utf16.count <= 512 else { return [] }
        return tools.filter {
            $0.name.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil ||
            $0.id.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    static func visibleNewest(_ tools: [ChatTool], limit: Int) -> [ChatTool] {
        Array(tools.reversed().prefix(max(0, limit)))
    }

    static func rowID(for toolID: String, in items: [ChatRowItem]) -> String? {
        for item in items {
            switch item.row.kind {
            case .tools(let tools):
                if tools.contains(where: { $0.id == toolID }) { return item.id }
            case .process(let group):
                if group.tools.contains(where: { $0.id == toolID }) { return item.id }
            default: break
            }
        }
        return nil
    }
}

enum ChatTimeline {
    static func replyRange(containing id: String,
                           messages: [ChatMessage]) -> ClosedRange<Int>? {
        guard let index = messages.firstIndex(where: { $0.id == id }),
              messages[index].role == "assistant" else { return nil }
        let turns = turnIDs(for: messages)
        let turnID = turns[id]
        func sameTurn(_ message: ChatMessage) -> Bool {
            guard message.role == "assistant" else { return false }
            guard let turnID else { return true }
            return turns[message.id] == turnID
        }
        var first = index
        while first > 0 && sameTurn(messages[first - 1]) {
            first -= 1
        }
        var last = index
        while last + 1 < messages.count && sameTurn(messages[last + 1]) {
            last += 1
        }
        return first...last
    }

    static func replyAnchor(for id: String, messages: [ChatMessage]) -> String {
        guard let range = replyRange(containing: id, messages: messages) else { return id }
        let final = messages[range].last(where: {
            ChatRenderableText.hasVisibleContent($0.content)
        })
        return final?.id ?? messages[range.upperBound].id
    }

    static func replyText(endingAt id: String, messages: [ChatMessage]) -> String {
        guard let range = replyRange(containing: id, messages: messages) else { return "" }
        return messages[range].map(\.content)
            .filter(ChatRenderableText.hasVisibleContent)
            .joined(separator: "\n\n")
    }

    static func replyProcessText(endingAt id: String, messages: [ChatMessage]) -> String {
        guard let end = messages.firstIndex(where: { $0.id == id }),
              messages[end].role == "assistant" else { return "" }
        var start = end
        while start > 0, messages[start - 1].role != "user" {
            start -= 1
        }
        let body = messages[start...end].map(\.content)
            .filter(ChatRenderableText.hasVisibleContent)
            .joined(separator: "\n\n")
        return body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func navigationNodes(messages: [ChatMessage],
                                tools: [ChatTool] = [],
                                notices: [ChatNotice] = [],
                                limit: Int = 300) -> [ChatNavigationNode] {
        let rows = build(messages: messages, tools: tools, notices: notices)
        return navigationNodes(rows: rows, messages: messages, limit: limit)
    }

    static func navigationNodes(items: [ChatRowItem],
                                messages: [ChatMessage],
                                limit: Int = 300) -> [ChatNavigationNode] {
        navigationNodes(rows: items.map(\.row), messages: messages, limit: limit)
    }

    private static func navigationNodes(rows: [ChatRow],
                                        messages: [ChatMessage],
                                        limit: Int) -> [ChatNavigationNode] {
        guard limit > 0 else { return [] }
        let users = messages.enumerated().compactMap { index, message -> ChatNavigationNode? in
            guard message.role == "user",
                  ChatRenderableText.hasVisibleContent(message.content)
                    || !message.attachmentPaths.isEmpty else { return nil }
            let preview = message.content
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return ChatNavigationNode(
                id: "m-\(message.id)", messageID: message.id,
                preview: preview.isEmpty ? "附件消息" : String(preview.prefix(100)),
                timestamp: message.timestamp, ordinal: index, kind: .question)
        }
        let questionIDs = Set(users.map(\.id))
        let supporting = rows.enumerated().compactMap { index, row -> ChatNavigationNode? in
            switch row.kind {
            case .message(let message):
                guard message.role == "assistant",
                      ChatRenderableText.hasVisibleContent(message.content)
                        || !message.attachmentPaths.isEmpty else { return nil }
                let preview = message.content
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return ChatNavigationNode(
                    id: row.id, messageID: message.id,
                    preview: preview.isEmpty ? "最终回答" : String(preview.prefix(100)),
                    timestamp: message.timestamp, ordinal: index, kind: .answer)
            case .tools(let group):
                guard !group.isEmpty else { return nil }
                let items = group.map { ChatToolSummary.Item(
                    name: $0.name, done: $0.done, isError: $0.isError) }
                let title = ChatToolSummary.title(items)
                let summary = ChatToolSummary.summary(items)
                return ChatNavigationNode(
                    id: row.id, messageID: row.id,
                    preview: summary.isEmpty ? title : "\(title) · \(summary)",
                    timestamp: nil, ordinal: index, kind: .tools)
            case .process(let group):
                let items = group.tools.map { ChatToolSummary.Item(
                    name: $0.name, done: $0.done, isError: $0.isError) }
                let title = ChatToolSummary.title(items)
                let summary = ChatToolSummary.summary(items)
                return ChatNavigationNode(
                    id: row.id, messageID: row.id,
                    preview: summary.isEmpty ? title : "\(title) · \(summary)",
                    timestamp: nil, ordinal: index, kind: .tools)
            case .notice(let notice):
                return ChatNavigationNode(
                    id: row.id, messageID: row.id,
                    preview: notice.message, timestamp: notice.timestamp,
                    ordinal: index, kind: .terminalNotice)
            case .day, .time:
                return nil
            }
        }
        if limit <= 200 {
            return Array(users.suffix(limit))
        }
        let questionLimited = Array(users.suffix(limit))
        let supportingLimited = Array(supporting.suffix(limit))
        let result = questionLimited + supportingLimited.filter { !questionIDs.contains($0.id) }
        return result.sorted { $0.ordinal < $1.ordinal }
    }

    static func build(messages: [ChatMessage], tools: [ChatTool], notices: [ChatNotice] = [],
                      calendar: Calendar = .current,
                      running: Bool = false,
                      completeTurnIDs: Set<String> = []) -> [ChatRow] {
        var rows: [ChatRow] = []
        let messagesByID = Dictionary(messages.map { ($0.id, $0) },
                                      uniquingKeysWith: { first, _ in first })
        let anchorTurnIDs = turnIDs(for: messages)
        var turnIDs = anchorTurnIDs
        let displayMessages = messages.filter { message in
            message.role != "assistant" || !message.attachmentPaths.isEmpty
                || ChatRenderableText.hasVisibleContent(message.content)
        }
        let visibleIDs = Set(displayMessages.map(\.id))
        let visible = visibleIDs
        var blankAnchors: [String: String] = [:]
        var blankWithoutPredecessor = Set<String>()
        var preceding: String?
        for message in messages {
            if visible.contains(message.id) { preceding = message.id }
            else if let preceding { blankAnchors[message.id] = preceding }
            else { blankWithoutPredecessor.insert(message.id) }
        }
        var byAnchor: [String: [ChatTool]] = [:]
        var trailing: [ChatTool] = []
        var seenTools = Set<String>()
        for tool in tools where seenTools.insert(tool.id).inserted {
            if let anchor = tool.afterMessageID {
                let resolved = visible.contains(anchor) ? anchor : blankAnchors[anchor]
                if let resolved {
                    byAnchor[resolved, default: []].append(tool)
                    if let message = messagesByID[resolved],
                       let turnID = anchorTurnIDs[message.id] {
                        turnIDs[resolved] = turnID
                    }
                }
                else if blankWithoutPredecessor.contains(anchor) { trailing.append(tool) }
            } else { trailing.append(tool) }
        }
        let processPlan = ChatProcessPlan.make(
            messages: messages, tools: tools, running: running,
            completeTurnIDs: completeTurnIDs, toolsByAnchor: byAnchor,
            turnIDs: anchorTurnIDs, visibleMessages: displayMessages)
        let processToolIDs = Set(processPlan.groupsByAnchor.values.flatMap {
            $0.tools.map(\.id)
        })
        var coalescedByAnchor: [String: [ChatTool]] = [:]
        var emittedAnchorByTurn: [String: [String]] = [:]
        var lastToolIDByTurn: [String: String] = [:]
        for message in displayMessages {
            guard let turnID = anchorTurnIDs[message.id] else { continue }
            guard let group = byAnchor[message.id] else { continue }
            let anchor = message.id
            if byAnchor[message.id] != nil, message.role != "user",
               !ChatRenderableText.hasVisibleContent(message.content), message.attachmentPaths.isEmpty,
               let previousID = lastToolIDByTurn[turnID],
               var previous = coalescedByAnchor[previousID] {
                previous.append(contentsOf: group)
                coalescedByAnchor[previousID] = previous
                emittedAnchorByTurn[turnID]?.removeAll { $0 == anchor }
            } else {
                coalescedByAnchor[anchor] = group
                emittedAnchorByTurn[turnID, default: []].append(anchor)
            }
            lastToolIDByTurn[turnID] = anchor
        }
        let emittedToolAnchors = Set(emittedAnchorByTurn.values.flatMap { $0 })
            .subtracting(processPlan.foldedMessageIDs)
        var seenMessages = Set<String>()
        var previous: ChatMessage?
        for message in displayMessages where seenMessages.insert(message.id).inserted {
            let date = message.timestamp.map { Date(timeIntervalSince1970: $0) }
            let turnID = turnIDs[message.id]
            var isContinuation = previous?.role == "assistant" && message.role == "assistant"
            if let group = processPlan.groupsByAnchor[message.id] {
                rows.append(ChatRow(id: "process-\(message.id)", kind: .process(group)))
            }
            if let previous,
               let previousDate = previous.timestamp.map({ Date(timeIntervalSince1970: $0) }),
               let date {
                let gap = date.timeIntervalSince(previousDate)
                if !calendar.isDate(date, inSameDayAs: previousDate) {
                    rows.append(ChatRow(id: "day-\(message.id)", kind: .day(calendar.startOfDay(for: date))))
                } else if gap >= ChatPresentation.groupWindow {
                    rows.append(ChatRow(id: "time-\(message.id)", kind: .time(date)))
                } else {
                    isContinuation = previous.role == message.role
                }
            }
            if processPlan.foldedMessageIDs.contains(message.id) {
            } else {
                rows.append(ChatRow(id: "m-\(message.id)", kind: .message(message),
                                    showsSender: !isContinuation, isContinuation: isContinuation,
                                    turnID: turnID, delivery: message.delivery))
            }
            previous = message
            if emittedToolAnchors.contains(message.id),
               let group = coalescedByAnchor[message.id]?.filter({
                   !processToolIDs.contains($0.id)
               }),
               let first = group.first {
                rows.append(ChatRow(id: "tools-\(first.id)", kind: .tools(group)))
            }
        }
        if let first = trailing.first {
            rows.append(ChatRow(id: "orphan-tools-\(first.id)", kind: .tools(trailing)))
        }
        func nextSignificantIndex(after index: Int, in rows: [ChatRow]) -> Int? {
            var next = index + 1
            while next < rows.count {
                switch rows[next].kind {
                case .time, .day: next += 1
                default: return next
                }
            }
            return nil
        }
        for notice in notices {
            rows.append(ChatRow(id: "notice-\(notice.id)", kind: .notice(notice)))
        }
        for i in rows.indices {
            guard case .message(let message) = rows[i].kind else { continue }
            if message.role == "user" { continue }
            let endsReply: Bool
            if let nextIndex = nextSignificantIndex(after: i, in: rows) {
                switch rows[nextIndex].kind {
                case .message(let value):
                    endsReply = value.role == "user"
                case .notice:
                    endsReply = true
                case .tools(let tools):
                    let isTrailing = nextSignificantIndex(after: nextIndex, in: rows) == nil
                    endsReply = isTrailing && tools.allSatisfy(\.done)
                case .process:
                    endsReply = false
                case .day, .time:
                    endsReply = false
                }
            } else {
                endsReply = true
            }
            if endsReply {
                rows[i].showsCopy = true
            }
        }
        return rows
    }

    static func turnIDs(for messages: [ChatMessage]) -> [String: String] {
        var result: [String: String] = [:]
        var current: String?
        var pendingAssistantID: String?
        for message in messages {
            if message.role == "user" {
                current = message.id
                pendingAssistantID = nil
                result[message.id] = message.id
            } else {
                let visible = !message.attachmentPaths.isEmpty
                    || ChatRenderableText.hasVisibleContent(message.content)
                if current == nil, pendingAssistantID == nil, visible {
                    pendingAssistantID = message.id
                    current = message.id
                }
                if let current { result[message.id] = current }
            }
        }
        return result
    }
}

struct ChatCellState: Equatable {
    var collapsed = false
    var toolsExpanded = false
    var processExpanded = false
    var expandedToolIDs: Set<String> = []
}

struct ChatNavigationNode: Identifiable, Equatable {
    let id: String
    let messageID: String
    let preview: String
    let timestamp: Double?
    let ordinal: Int
    var kind: ChatNavigationKind = .question
}

enum ChatNavigationKind: String, CaseIterable, Identifiable {
    case question
    case answer
    case tools
    case terminalNotice

    var id: String { rawValue }
    var title: String {
        switch self {
        case .question: return "问题"
        case .answer: return "最终回答"
        case .tools: return "工具过程"
        case .terminalNotice: return "回复状态"
        }
    }
    var icon: String {
        switch self {
        case .question: return "questionmark.bubble"
        case .answer: return "text.bubble"
        case .tools: return "wrench.and.screwdriver"
        case .terminalNotice: return "exclamationmark.bubble"
        }
    }
}

enum ChatPresentation {
    static let collapseLimit = 2400
    static let groupSpacing: Double = 8
    static let groupWindow: TimeInterval = 600
    static func showsCopy(for row: ChatRow) -> Bool { row.showsCopy }
    static func showsTimeLabel(for row: ChatRow) -> Bool {
        if case .message(let message) = row.kind { return message.timestamp != nil }
        return false
    }
    static func topSpacing(for row: ChatRow) -> Double {
        if case .tools = row.kind { return 2 }
        if case .process = row.kind { return 2 }
        return groupSpacing
    }
    static func timeLabel(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        var style = Date.FormatStyle().hour().minute()
        style.locale = Locale(identifier: "zh_CN")
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        let clock = date.formatted(style)
        if calendar.isDate(date, inSameDayAs: now) { return clock }
        return dayLabel(calendar.startOfDay(for: date), now: now, calendar: calendar) + " " + clock
    }

    static func isCollapsible(_ text: String) -> Bool {
        text.count > collapseLimit
    }

    static func collapsedPreview(_ text: String) -> String {
        guard text.count > collapseLimit else { return text }
        return String(text.prefix(collapseLimit)) + "…"
    }

    static func replyActionsVisible(isStreaming: Bool, showsCopy: Bool,
                                    isCollapsible: Bool) -> Bool {
        !isStreaming && (showsCopy || isCollapsible)
    }

    static func shortAge(_ date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(Int(seconds / 60))分" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))小时" }
        let days = Int(seconds / 86_400)
        if days == 1 { return "昨天" }
        if days < 7 { return "\(days)天" }
        var style = Date.FormatStyle().month(.defaultDigits).day()
        if Calendar.current.component(.year, from: date) != Calendar.current.component(.year, from: now) {
            style = style.year()
        }
        style.locale = Locale(identifier: "zh_CN")
        return date.formatted(style)
    }

    static func dayLabel(_ day: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "今天" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now)),
           calendar.isDate(day, inSameDayAs: yesterday) { return "昨天" }
        var style = Date.FormatStyle().month(.defaultDigits).day()
        if calendar.component(.year, from: day) == calendar.component(.year, from: now) {
            style = style.weekday(.wide)
        } else {
            style = style.year()
        }
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        style.locale = Locale(identifier: "zh_CN")
        return day.formatted(style)
    }
}
