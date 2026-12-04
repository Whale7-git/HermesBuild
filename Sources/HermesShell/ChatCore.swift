import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum ChatStopHTTPError: Error {
    case rejected(Int)
}

struct SSEFrame: Sendable {
    var event: String
    var data: String
    var id: String?
    var mappedText: String? = nil
}

struct GatewayPendingControlSnapshot: Sendable {
    let frames: [SSEFrame]
    let hasIncompleteControl: Bool
}

struct ChatPendingClarify: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let runID: String
    let requestID: String
    let executionGeneration: Int
    let question: String
    let choices: [String]
    let multiSelect: Bool

    var isOpenEnded: Bool { choices.isEmpty }

    static func make(from frame: SSEFrame, runID: String?) -> ChatPendingClarify? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(frame.data.utf8)))
                as? [String: Any] else { return nil }
        let question = ["question", "message", "description"]
            .compactMap { object[$0] as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        guard let question else { return nil }
        guard let requestID = (object["request_id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !requestID.isEmpty else { return nil }
        guard let generation = object["execution_generation"] as? Int else { return nil }
        var seen = Set<String>()
        let choices = ((object["choices"] as? [Any])?.compactMap { $0 as? String } ?? [])
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        let multi = object["multi_select"] as? Bool ?? false
        return ChatPendingClarify(
            id: requestID,
            runID: runID ?? "",
            requestID: requestID,
            executionGeneration: generation,
            question: question,
            choices: choices,
            multiSelect: multi)
    }
}

struct SSEParser {
    private var event = "message"
    private var data: [String] = []
    private var lastID: String?

    mutating func feed(line: String) -> SSEFrame? {
        var line = line
        if line.hasSuffix("\r") { line.removeLast() }
        if line.isEmpty {
            defer { event = "message"; data = [] }
            guard !data.isEmpty else { return nil }
            return SSEFrame(event: event, data: data.joined(separator: "\n"), id: lastID)
        }
        let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let field = String(pair[0])
        var value = pair.count > 1 ? String(pair[1]) : ""
        if value.hasPrefix(" ") { value.removeFirst() }
        if field == "event" { event = value.isEmpty ? "message" : value }
        if field == "data" { data.append(value) }
        if field == "id", !value.contains("\u{0}") { lastID = value }
        return nil
    }
}

enum ChatDeliveryState: String, Codable, Equatable, Sendable {
    case confirmed
    case queued
    case submitting
    case accepted
    case unconfirmed
    case outboxUncertain
}

struct ChatMessage: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var role: String
    var content: String
    var timestamp: Double? = nil
    var sourceIndex: Int? = nil
    var attachmentPaths: [String] = []
    var displayKind: String? = nil
    var delivery: ChatDeliveryState = .confirmed
}

enum ChatBackgroundEnvelope {
    static let closingMarker = "[/OUT-OF-BAND USER MESSAGE]"

    static func userBody(_ message: ChatMessage) -> String? {
        guard message.role == "user",
              message.displayKind?.lowercased() == "internal_notification" else {
            return nil
        }
        let raw = message.content
        guard raw.hasPrefix("[OUT-OF-BAND USER MESSAGE —"),
              raw.hasSuffix(closingMarker),
              let headerEnd = raw.range(of: "]\n") else { return nil }
        let end = raw.index(raw.endIndex, offsetBy: -closingMarker.count)
        guard headerEnd.upperBound <= end else { return nil }
        return String(raw[headerEnd.upperBound..<end])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct ChatTurnFocusProof: Equatable, Sendable {
    let localID: String
    let historyEnd: Int?
    let knownIDs: Set<String>
    let text: String
    let attachmentPaths: Set<String>

    func targetID(in messages: [ChatMessage], coveredFrom: Int) -> String? {
        if messages.contains(where: {
            $0.id == localID && $0.role == "user" && $0.sourceIndex == nil
                && $0.content == text && Set($0.attachmentPaths) == attachmentPaths
        }) { return localID }
        guard let historyEnd, coveredFrom <= historyEnd else { return nil }
        let candidates = messages.filter { message in
            guard let index = message.sourceIndex else { return false }
            return index >= historyEnd && !knownIDs.contains(message.id)
                && message.role == "user" && ChatBackgroundEnvelope.userBody(message) == nil
        }
        guard candidates.count == 1, let message = candidates.first,
              message.content == text, Set(message.attachmentPaths) == attachmentPaths else { return nil }
        return message.id
    }
}

enum ChatRenderableText {
    static func hasVisibleContent(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            guard !scalar.properties.isWhitespace else { return false }
            switch scalar.properties.generalCategory {
            case .control, .format:
                return false
            default:
                return true
            }
        }
    }
}

enum ChatNoticeKind: String, Codable, Equatable, Sendable {
    case cancelled
    case failed
    case interrupted
    case workLimit
    case stopped
}

struct ChatNotice: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var kind: ChatNoticeKind
    var message: String
    var timestamp: Double? = nil
}

struct ChatTool: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var name: String
    var args: String
    var result: String
    var done: Bool
    var isError: Bool
    var afterMessageID: String? = nil
    var uncachedResultBytes: Int? = nil
    var uncachedArgsBytes: Int? = nil
}

struct ChatStreamingTailSnapshot: Equatable {
    let messages: [ChatMessage]
    let tools: [ChatTool]
    let notices: [ChatNotice]
    let running: Bool
    let toolsAreLive: Bool
    let transcriptRevision: UInt64
    let transcriptStructureRevision: UInt64
    var transcriptStructureID: UUID? = nil
}

enum ChatStreamingTailProof {
    static func canReplaceTail(from previous: ChatStreamingTailSnapshot,
                               to next: ChatStreamingTailSnapshot) -> Bool {
        guard let structureID = previous.transcriptStructureID,
              next.transcriptStructureID == structureID,
              next.transcriptRevision > previous.transcriptRevision,
              next.transcriptStructureRevision == previous.transcriptStructureRevision,
              previous.running == next.running,
              previous.toolsAreLive == next.toolsAreLive,
              previous.messages.count == next.messages.count,
              previous.messages.count > 0,
              let oldLast = previous.messages.last,
              let newLast = next.messages.last,
              oldLast.id == newLast.id,
              oldLast.role == newLast.role,
              oldLast.sourceIndex == newLast.sourceIndex,
              oldLast.timestamp == newLast.timestamp,
              oldLast.attachmentPaths == newLast.attachmentPaths,
              oldLast.displayKind == newLast.displayKind,
              oldLast.content != newLast.content || oldLast.delivery != newLast.delivery,
              ChatRenderableText.hasVisibleContent(newLast.content)
                || !newLast.attachmentPaths.isEmpty else {
            return false
        }
        return true
    }
}

protocol HermesErrorPresentationProviding: Error {
    var userFacingMessage: String { get }
    var diagnosticCategory: String { get }
}

enum ChatCoreError: Error, LocalizedError {
    case malformed(String)
    case server(String)
    var errorDescription: String? {
        switch self {
        case .malformed(let description): return "Invalid chat protocol: \(description)"
        case .server(let description): return description
        }
    }
}

extension ChatCoreError: HermesErrorPresentationProviding {
    var userFacingMessage: String {
        switch self {
        case .malformed:
            return HermesErrorPresentation.unreadableServerData
        case .server(let detail):
            return HermesErrorPresentation.sanitizedServerMessage(detail)
        }
    }

    var diagnosticCategory: String {
        switch self {
        case .malformed: return "chat-core:malformed"
        case .server: return "chat-core:server"
        }
    }
}

enum HermesErrorPresentation {
    static let unreadableServerData = "服务返回的数据无法读取，请刷新后重试。"
    static let serverFailure = "服务返回错误，请稍后重试。"
    static let maxServerMessageUTF8Bytes = 240

    static func userMessage(for error: Error) -> String {
        if let presented = error as? HermesErrorPresentationProviding {
            return presented.userFacingMessage
        }
        return sanitizedServerMessage(error.localizedDescription)
    }

    static func sanitizedServerMessage(
        _ raw: String,
        fallback: String = serverFailure
    ) -> String {
        var normalized = ""
        normalized.reserveCapacity(raw.count)
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            let category = scalar.properties.generalCategory
            if scalar.properties.isWhitespace || category == .lineSeparator ||
                category == .paragraphSeparator {
                if !normalized.isEmpty { pendingSpace = true }
                continue
            }
            if category == .control || category == .format { continue }
            if pendingSpace {
                normalized.unicodeScalars.append(" ")
                pendingSpace = false
            }
            normalized.unicodeScalars.append(scalar)
        }
        for (pattern, replacement) in serverSecretPatterns {
            normalized = normalized.replacingOccurrences(
                of: pattern, with: replacement, options: .regularExpression)
        }
        normalized = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return fallback }
        guard normalized.utf8.count > maxServerMessageUTF8Bytes else { return normalized }

        let budget = maxServerMessageUTF8Bytes - "…".utf8.count
        var result = ""
        var used = 0
        for character in normalized {
            let width = String(character).utf8.count
            guard used + width <= budget else { break }
            result.append(character)
            used += width
        }
        while result.last == " " { result.removeLast() }
        return result.isEmpty ? fallback : result + "…"
    }

    private static let serverSecretPatterns: [(String, String)] = [
        (#"(?i)\b(authorization)\b\s*[:=]\s*(?:bearer\s+)?[^\s,;]+"#,
         "$1: [已隐藏]"),
        (#"(?i)\b(cookie|set-cookie)\b\s*[:=]\s*[^\s;]+(?:\s*;\s*[^\s]+)*"#,
         "$1: [已隐藏]"),
        (#"(?i)\bbearer\s+[A-Za-z0-9._~+/=-]+"#, "Bearer [已隐藏]"),
        (#"(?i)([?&](?:token|api[_-]?key|key|secret|password|passwd|access[_-]?token|refresh[_-]?token|sig|signature)=)[^&#\s]+"#,
         "$1[已隐藏]"),
        (#"(?i)\b(token|api[_-]?key|secret|password|passwd|access[_-]?token|refresh[_-]?token|client[_-]?secret|session[_-]?key)\b("?\s*[:=]\s*"?)[^\s,;&#"]+"#,
         "$1$2[已隐藏]"),
        (#"(?i)("(?:authorization|proxy-authorization|cookie|set-cookie|token|api[_-]?key|key|secret|password|passwd|access[_-]?token|refresh[_-]?token|client[_-]?secret|session[_-]?key)"\s*:\s*)"(?:\\.|[^"\\])*""#,
         "$1\"[已隐藏]\""),
        (#"(?i)(https?://[^/\s:@]+:)[^@\s/]+@"#, "$1[已隐藏]@")
    ]
}

private func contentText(_ value: Any?) -> String {
    if let text = value as? String { return text }
    guard let parts = value as? [[String: Any]] else { return "" }
    return parts.compactMap { part -> String? in
        guard (part["type"] as? String) == "text" else { return nil }
        return part["text"] as? String
    }.joined()
}

private func displayValue(_ value: Any?) -> String {
    guard let value, !(value is NSNull) else { return "" }
    if let text = value as? String { return text }
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]),
          let text = String(data: data, encoding: .utf8) else { return "" }
    return text
}

private func doubleValue(_ value: Any?) -> Double? {
    if let d = value as? Double { return d }
    if let n = value as? NSNumber { return n.doubleValue }
    if let s = value as? String, let d = Double(s) { return d }
    return nil
}

private func stableMessageID(_ row: [String: Any], sessionID: String, index: Int) -> String {
    if let value = row["message_id"] as? String, !value.isEmpty { return value }
    if let value = row["id"] as? String, !value.isEmpty { return value }
    if let number = row["id"] as? NSNumber { return "\(sessionID):id:\(number.intValue)" }
    return "\(sessionID):message:\(index)"
}

private func historyTool(_ row: [String: Any], fallbackID: String) -> ChatTool {
    ChatTool(
        id: row["tid"] as? String ?? row["id"] as? String ?? row["tool_call_id"] as? String ?? fallbackID,
        name: row["name"] as? String ?? "Tool",
        args: displayValue(row["args"]),
        result: displayValue(row["result"] ?? row["snippet"] ?? row["preview"]),
        done: row["done"] as? Bool ?? false,
        isError: row["is_error"] as? Bool ?? false
    )
}

private func mergeTool(_ incoming: ChatTool, into tools: inout [ChatTool]) {
    guard let index = tools.firstIndex(where: { $0.id == incoming.id }) else {
        tools.append(incoming)
        return
    }
    if incoming.name != "Tool" { tools[index].name = incoming.name }
    if !incoming.args.isEmpty { tools[index].args = incoming.args }
    if !incoming.result.isEmpty { tools[index].result = incoming.result }
    if let anchor = incoming.afterMessageID { tools[index].afterMessageID = anchor }
    tools[index].done = tools[index].done || incoming.done
    tools[index].isError = tools[index].isError || incoming.isError
}

struct ChatUsage: Codable, Equatable, Sendable {
    var inputTokens: Int?
    var outputTokens: Int?
    var promptTokens: Int?
    var contextLength: Int?
    var cost: Double?
    var estimated: Bool
    init(fields: [String: Any]) {
        let maxTokens = 1_000_000_000_000_000.0
        func positive(_ names: [String]) -> Int? {
            for name in names {
                if let n = doubleValue(fields[name]), n.isFinite, n > 0, n <= maxTokens { return Int(n) }
            }
            return nil
        }
        inputTokens = positive(["input_tokens", "prompt_tokens"])
        outputTokens = positive(["output_tokens", "completion_tokens"])
        promptTokens = positive(["last_prompt_tokens"])
        contextLength = positive(["context_length"])
        cost = doubleValue(fields["estimated_cost"]).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        estimated = fields["last_prompt_tokens_estimated"] as? Bool ?? false
    }
    var contextFraction: Double? {
        guard let promptTokens, let contextLength, contextLength > 0 else { return nil }
        let fraction = Double(promptTokens) / Double(contextLength)
        return fraction.isFinite ? fraction : nil
    }
    var hasReportedValues: Bool {
        inputTokens != nil || outputTokens != nil || promptTokens != nil
            || contextLength != nil || cost != nil
    }
    func merging(_ newer: ChatUsage) -> ChatUsage {
        var result = self
        result.inputTokens = newer.inputTokens ?? inputTokens
        result.outputTokens = newer.outputTokens ?? outputTokens
        result.contextLength = newer.contextLength ?? contextLength
        result.cost = newer.cost ?? cost
        if let prompt = newer.promptTokens { result.promptTokens = prompt; result.estimated = newer.estimated }
        return result
    }
}

struct MessageForkPlan: Equatable {
    let keepCount: Int
    let text: String
    let sourceMessageID: String
    let sendImmediately: Bool
    var attachmentPaths: [String] = []
    static func edit(messageID: String, messages: [ChatMessage]) throws -> Self {
        guard let message = messages.first(where: { $0.id == messageID }),
              message.role == "user", let index = message.sourceIndex else {
            throw ChatCoreError.server("消息位置未确认，请刷新后重试。")
        }
        return Self(keepCount: index, text: message.content, sourceMessageID: message.id, sendImmediately: false, attachmentPaths: message.attachmentPaths)
    }
    static func regenerate(messageID: String, messages: [ChatMessage]) throws -> Self {
        guard let index = messages.firstIndex(where: { $0.id == messageID }), messages[index].role == "assistant",
              let user = messages[..<index].last(where: { $0.role == "user" }), let offset = user.sourceIndex else {
            throw ChatCoreError.server("尚未加载对应的问题，请加载更早消息或刷新。")
        }
        return Self(keepCount: offset, text: user.content, sourceMessageID: user.id, sendImmediately: true, attachmentPaths: user.attachmentPaths)
    }
}

enum ActiveRunEvidence: Equatable, Sendable {
    case active(String)
    case absent
    case unknown
}

struct SessionRunEvidence: Sendable {
    let sessionID: String
    let evidence: ActiveRunEvidence
    let pendingControls: GatewayPendingControlSnapshot?
    var unavailableRunID: String? = nil
    var serverStatus: String? = nil
}

struct ChatSnapshot: Sendable {
    let sessionID: String
    let messages: [ChatMessage]
    let tools: [ChatTool]
    let activeStreamID: String?
    let activeRunEvidence: ActiveRunEvidence
    let olderOffset: Int
    let readOnly: Bool
    let messagesTruncated: Bool
    let rawMessageEndIndex: Int
    let model: String?
    let modelProvider: String?
    let usage: ChatUsage
    let gatewayPendingControls: GatewayPendingControlSnapshot?
    let unavailableRunID: String?

    init(page: ChatSnapshot, run: SessionRunEvidence) throws {
        guard page.sessionID == run.sessionID else { throw ChatCoreError.malformed("run scope mismatch") }
        sessionID = page.sessionID
        messages = page.messages
        tools = page.tools
        activeRunEvidence = run.evidence
        if case .active(let id) = run.evidence { activeStreamID = id }
        else { activeStreamID = nil }
        olderOffset = page.olderOffset
        readOnly = page.readOnly
        messagesTruncated = page.messagesTruncated
        rawMessageEndIndex = page.rawMessageEndIndex
        model = page.model
        modelProvider = page.modelProvider
        usage = page.usage
        gatewayPendingControls = run.pendingControls
        unavailableRunID = run.evidence == .unknown ? run.unavailableRunID : nil
    }

    init(contentPagesNewestFirst pages: [ChatSnapshot]) throws {
        guard let head = pages.first, let oldest = pages.last else {
            throw ChatCoreError.malformed("empty history coverage")
        }
        for index in pages.indices {
            let page = pages[index]
            guard page.sessionID == head.sessionID, !page.readOnly else {
                throw ChatCoreError.malformed("history coverage scope mismatch")
            }
            if index > 0 {
                let newer = pages[index - 1]
                guard page.rawMessageEndIndex == newer.olderOffset,
                      page.olderOffset < newer.olderOffset else {
                    throw ChatCoreError.malformed("history coverage gap")
                }
            }
        }
        let rows = pages.reversed().flatMap(\.messages)
        guard Set(rows.map(\.id)).count == rows.count,
              Set(rows.compactMap(\.sourceIndex)).count == rows.count else {
            throw ChatCoreError.malformed("ambiguous history identities")
        }
        var combinedTools: [ChatTool] = []
        for page in pages.reversed() {
            for tool in page.tools {
                if let i = combinedTools.firstIndex(where: { $0.id == tool.id }) {
                    mergeTool(tool, into: &combinedTools)
                    if combinedTools[i].afterMessageID == nil {
                        combinedTools[i].afterMessageID = tool.afterMessageID
                    }
                } else { combinedTools.append(tool) }
            }
        }
        sessionID = head.sessionID
        messages = rows
        tools = combinedTools
        activeStreamID = nil
        activeRunEvidence = .unknown
        olderOffset = oldest.olderOffset
        readOnly = false
        messagesTruncated = pages.contains { $0.messagesTruncated }
        rawMessageEndIndex = head.rawMessageEndIndex
        model = head.model
        modelProvider = head.modelProvider
        usage = head.usage
        gatewayPendingControls = nil
        unavailableRunID = nil
    }

    init(data: Data, runStatusUnknown: Bool = false,
         gatewayPendingControls: GatewayPendingControlSnapshot? = nil,
         unavailableRunID: String? = nil) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ChatCoreError.malformed("expected object")
        }
        if let error = root["error"], !(error is NSNull), !(error as? String == "") {
            throw ChatCoreError.server(error as? String ?? "Server returned an error")
        }
        guard let session = (root["session"] ?? root) as? [String: Any],
              let id = session["session_id"] as? String, !id.isEmpty,
              let rows = session["messages"] as? [[String: Any]] else {
            throw ChatCoreError.malformed("expected session_id and messages array")
        }
        if let calls = session["tool_calls"], !(calls is NSNull), !(calls is [[String: Any]]) {
            throw ChatCoreError.malformed("expected tool_calls array")
        }
        sessionID = id
        self.gatewayPendingControls = gatewayPendingControls
        self.unavailableRunID = runStatusUnknown ? unavailableRunID : nil
        let offset = max(0, session["_messages_offset"] as? Int ?? 0)
        guard offset <= Int.max - rows.count else {
            throw ChatCoreError.malformed("history offset exceeds supported range")
        }
        olderOffset = offset
        rawMessageEndIndex = offset + rows.count
        messagesTruncated = session["_messages_truncated"] as? Bool ?? false
        readOnly = session["read_only"] as? Bool ?? false
        let rawModel = (session["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        model = (rawModel?.isEmpty ?? true) ? nil : rawModel
        let rawProvider = (session["model_provider"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        modelProvider = (rawProvider?.isEmpty ?? true) ? nil : rawProvider
        let active = (session["active_stream_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        activeStreamID = active?.isEmpty == false ? active : nil
        if runStatusUnknown {
            activeRunEvidence = .unknown
        } else if let activeStreamID {
            activeRunEvidence = .active(activeStreamID)
        } else {
            activeRunEvidence = .absent
        }
        usage = ChatUsage(fields: session)
        messages = rows.enumerated().compactMap { index, row in
            let role = row["role"] as? String ?? ""
            guard role == "assistant" || role == "user" else { return nil }
            let text = contentText(row["content"])
            let paths = AttachmentHistory.paths(content: row["content"], attachments: row["attachments"])
            let visibleText = role == "user" && !paths.isEmpty
                ? AttachmentHistory.textWithoutGatewayFileLines(text) : text
            guard ChatRenderableText.hasVisibleContent(visibleText) || !paths.isEmpty else { return nil }
            let messageID = stableMessageID(row, sessionID: id, index: offset + index)
            return ChatMessage(id: messageID, role: role, content: visibleText, timestamp: doubleValue(row["timestamp"]),
                               sourceIndex: offset + index, attachmentPaths: paths,
                               displayKind: row["display_kind"] as? String)
        }
        var cards: [ChatTool] = []
        var provenAnchors: [String: String] = [:]
        var ambiguousToolIDs = Set<String>()
        for (index, row) in (session["tool_calls"] as? [[String: Any]] ?? []).enumerated() {
            mergeTool(historyTool(row, fallbackID: "\(id):tool:\(offset):\(index)"), into: &cards)
        }
        var lastVisibleMessageID:String?
        let visibleIDs = Set(messages.map(\.id))
        for (index, row) in rows.enumerated() {
            let messageID = stableMessageID(row, sessionID: id, index: offset + index)
            let role = row["role"] as? String
            if (role == "user" || role == "assistant"), visibleIDs.contains(messageID) {
                lastVisibleMessageID = messageID
            }
            if role == "assistant" {
                for (callIndex, call) in (row["tool_calls"] as? [[String: Any]] ?? []).enumerated() {
                    var normalized = call
                    if let function = call["function"] as? [String: Any] {
                        normalized["name"] = function["name"]
                        normalized["args"] = function["arguments"]
                    }
                    var card = historyTool(normalized, fallbackID: "\(id):message:\(offset + index):tool:\(callIndex)")
                    card.afterMessageID = lastVisibleMessageID
                    mergeTool(card, into: &cards)
                }
            } else if role == "tool" {
                let toolID = row["tool_call_id"] as? String ?? row["tid"] as? String
                    ?? "\(id):message:\(offset + index):tool-result"
                let result = row["result"].map(displayValue) ?? contentText(row["content"])
                mergeTool(ChatTool(id: toolID, name: row["name"] as? String ?? "Tool", args: "",
                                   result: result, done: true, isError: row["is_error"] as? Bool ?? false), into: &cards)
                if !toolID.isEmpty, let anchor = lastVisibleMessageID {
                    if let previous = provenAnchors[toolID], previous != anchor {
                        ambiguousToolIDs.insert(toolID)
                    } else {
                        provenAnchors[toolID] = anchor
                    }
                }
            }
        }
        for index in cards.indices where cards[index].afterMessageID == nil {
            let toolID = cards[index].id
            if !ambiguousToolIDs.contains(toolID), let anchor = provenAnchors[toolID] {
                cards[index].afterMessageID = anchor
            }
        }
        tools = cards
    }

    func confirmsRunFinished(afterRawIndex boundary: Int?) -> Bool {
        guard activeRunEvidence == .absent, let boundary else { return false }
        let fresh = messages.filter { message in
            guard let sourceIndex = message.sourceIndex else { return false }
            return sourceIndex >= boundary
        }
        guard fresh.contains(where: { $0.role == "user" }) else { return false }
        return fresh.last?.role == "assistant"
    }

    var confirmsRunFinished: Bool {
        guard activeRunEvidence == .absent else { return false }
        guard let last = messages.last else { return false }
        if last.role == "assistant" { return true }
        return !messages.isEmpty && usage.hasReportedValues
    }
}

enum RunTerminalStatus: String, Codable, Equatable, Sendable {
    case completed, failed, cancelled, interrupted

    var notice: String {
        switch self {
        case .completed: return "回复已完成，内容已同步。"
        case .failed: return "回复生成失败，已同步现有内容；请查看错误。"
        case .cancelled: return "回复已取消，内容已同步。"
        case .interrupted: return "回复中断，内容已同步。"
        }
    }
}

enum RunTerminalEvidence {
    static func explicitlyEmptyReply(_ frame: SSEFrame) -> Bool {
        guard outcome(of: frame) == .completed,
              let body = (try? JSONSerialization.jsonObject(with: Data(frame.data.utf8))) as? [String: Any] else { return false }
        return body["empty_output"] as? Bool == true
    }

    static func outcome(of frame: SSEFrame) -> RunTerminalStatus? {
        let body = (try? JSONSerialization.jsonObject(with: Data(frame.data.utf8))) as? [String: Any]
        let status = (body?["status"] as? String)?.lowercased()
        switch frame.event {
        case "done": return .completed // caller validates the snapshot identity first
        case "cancel":
            let message = body?["message"] as? String
            return status == "interrupted" || message == "interrupted" || message == "partial"
                ? .interrupted : .cancelled
        case "stream_end":
            if status == "work_limit" { return .interrupted }
            if let status { return RunTerminalStatus(rawValue: status) }
            return nil
        case "apperror", "error":
            return status == "failed" ? .failed : nil
        default: return nil
        }
    }
}

struct RecoveryHistoryWalk {
    let ownerID: String
    let boundary: Int
    let knownIDs: Set<String>
    let text: String
    let attachmentPaths: Set<String>
    let head: ChatSnapshot
    private(set) var cursor: Int
    private(set) var userCount = 0
    private(set) var matchingAcceptedUsers = 0
    private(set) var matchingPendingUsers = 0
    private var newestFresh: ChatMessage?
    private(set) var matchingAnsweredUsers = 0
    private var assistantSinceNextUser = false

    init?(ownerID: String, boundary: Int, knownIDs: Set<String>, text: String,
          attachmentPaths: Set<String>, head: ChatSnapshot) {
        guard boundary >= 0, head.rawMessageEndIndex >= boundary,
              head.activeRunEvidence == .absent, !head.readOnly else { return nil }
        self.ownerID = ownerID
        self.boundary = boundary
        self.knownIDs = knownIDs
        self.text = text
        self.attachmentPaths = attachmentPaths
        self.head = head
        self.cursor = head.rawMessageEndIndex
        guard append(head) else { return nil }
    }

    func matchesHead(_ snapshot: ChatSnapshot) -> Bool {
        snapshot.sessionID == head.sessionID && !snapshot.readOnly &&
            snapshot.activeRunEvidence == .absent &&
            snapshot.olderOffset == head.olderOffset &&
            snapshot.rawMessageEndIndex == head.rawMessageEndIndex &&
            snapshot.messages == head.messages && snapshot.tools == head.tools
    }

    @discardableResult
    mutating func append(_ page: ChatSnapshot) -> Bool {
        guard page.activeRunEvidence == .absent else { return false }
        return appendContentPage(page)
    }

    @discardableResult
    mutating func appendContentPage(_ page: ChatSnapshot) -> Bool {
        guard page.sessionID == head.sessionID, !page.readOnly,
              page.rawMessageEndIndex == cursor, page.olderOffset < cursor else { return false }
        for row in page.messages.reversed() {
            guard let index = row.sourceIndex, index >= boundary,
                  !knownIDs.contains(row.id), ChatBackgroundEnvelope.userBody(row) == nil else { continue }
            if newestFresh == nil { newestFresh = row }
            if row.role == "assistant" { assistantSinceNextUser = true }
            if row.role == "user" {
                userCount = min(2, userCount + 1)
                let paths = Set(row.attachmentPaths)
                if row.content == text && paths == attachmentPaths {
                    matchingAcceptedUsers = min(2, matchingAcceptedUsers + 1)
                    if assistantSinceNextUser {
                        matchingAnsweredUsers = min(2, matchingAnsweredUsers + 1)
                    }
                }
                if row.content.trimmingCharacters(in: .whitespacesAndNewlines) == text &&
                    attachmentPaths.isSubset(of: paths) {
                    matchingPendingUsers = min(2, matchingPendingUsers + 1)
                }
                assistantSinceNextUser = false
            }
        }
        cursor = page.olderOffset
        return true
    }

    var complete: Bool { cursor <= boundary }

    func provesAccepted(_ receipt: ActiveTurnRecovery, requireReply: Bool,
                        allowAdditionalUsers: Bool = false) -> Bool {
        guard complete, ownerID == receipt.runID, boundary == receipt.historyEnd,
              knownIDs == receipt.knownIDs, text == receipt.text,
              attachmentPaths == receipt.attachmentPaths else { return false }
        if allowAdditionalUsers && receipt.terminalStatus == .completed {
            if matchingAcceptedUsers == 1 && matchingAnsweredUsers == 1 { return true }
        }
        guard userCount == 1, matchingAcceptedUsers == 1 else { return false }
        if newestFresh?.role == "assistant" { return true }
        return !requireReply && newestFresh?.role == "user" &&
            (receipt.terminalAllowsEmptyReply == true || receipt.commandAllowsEmptyReply == true)
    }

    var provesPendingDelivery: Bool { complete && userCount == 1 && matchingPendingUsers == 1 }
    var provesPendingAbsence: Bool { complete && userCount == 0 }
}

struct ActiveTurnRecovery: Codable, Equatable, Sendable {
    let runID: String
    let historyEnd: Int?
    let knownIDs: Set<String>
    let text: String
    let attachmentPaths: Set<String>
    var terminalStatus: RunTerminalStatus? = nil
    var terminalAllowsEmptyReply: Bool? = nil
    var commandAllowsEmptyReply: Bool? = nil
    var pendingSendID: String? = nil
    var queuedTurnID: String? = nil
    var submissionKey: String? = nil
    var submittedAt: Double? = nil

    func historyContentSettlement(in pages: [ChatSnapshot]) -> HistoryContentSettlement? {
        guard let newest = pages.first, let oldest = pages.last,
              let historyEnd, oldest.olderOffset <= historyEnd else { return nil }
        for index in pages.indices {
            let page = pages[index]
            guard page.sessionID == newest.sessionID, !page.readOnly else { return nil }
            if index > 0 {
                let later = pages[index - 1]
                guard page.rawMessageEndIndex == later.olderOffset,
                      page.olderOffset < later.olderOffset else { return nil }
            }
        }
        let fresh = pages.reversed().flatMap(\.messages).filter {
            guard let index = $0.sourceIndex else { return false }
            return index >= historyEnd && !knownIDs.contains($0.id)
                && ChatBackgroundEnvelope.userBody($0) == nil
        }
        let answered = fresh.indices.compactMap { index -> (ChatMessage, ChatMessage)? in
            let sent = fresh[index]
            guard sent.role == "user", sent.content == text,
                  Set(sent.attachmentPaths) == attachmentPaths else { return nil }
            let turn = fresh.dropFirst(index + 1).prefix { $0.role != "user" }
            guard let reply = turn.last(where: { $0.role == "assistant" }) else { return nil }
            return (sent, reply)
        }
        guard answered.count == 1, let match = answered.first,
              let sentIndex = match.0.sourceIndex,
              let replyIndex = match.1.sourceIndex, replyIndex > sentIndex else {
            return nil
        }
        return HistoryContentSettlement(
            historyEnd: historyEnd,
            coveredFrom: oldest.olderOffset,
            coveredTo: newest.rawMessageEndIndex,
            userMessageID: match.0.id,
            userSourceIndex: sentIndex,
            replyMessageID: match.1.id,
            replySourceIndex: replyIndex)
    }

    func confirmsCompletion(in snap: ChatSnapshot) -> Bool {
        confirmsCompletion(in: [snap])
    }

    func confirmsCompletion(in pages: [ChatSnapshot], allowEmptyReply: Bool = false,
                            allowAdditionalUsers: Bool = false) -> Bool {
        guard let newest = pages.first, let oldest = pages.last,
              let historyEnd, newest.activeRunEvidence == .absent, !newest.readOnly,
              oldest.olderOffset <= historyEnd else { return false }
        for index in pages.indices {
            let page = pages[index]
            guard page.sessionID == newest.sessionID,
                  page.activeRunEvidence == .absent, !page.readOnly else { return false }
            if index > 0 {
                let later = pages[index - 1]
                guard page.rawMessageEndIndex == later.olderOffset,
                      page.olderOffset < later.olderOffset else { return false }
            }
        }
        let fresh = pages.reversed().flatMap { $0.messages }.filter {
            guard let index = $0.sourceIndex else { return false }
            return index >= historyEnd && !knownIDs.contains($0.id)
                && ChatBackgroundEnvelope.userBody($0) == nil
        }
        let newUsers = fresh.filter { $0.role == "user" }
        if allowAdditionalUsers && terminalStatus == .completed {
            let matches = newUsers.filter {
                $0.content == text && Set($0.attachmentPaths) == attachmentPaths
            }
            if matches.count == 1, let sent = matches.first,
               let start = fresh.firstIndex(where: { $0.id == sent.id }) {
                let ownReply = fresh.dropFirst(start + 1).prefix { $0.role != "user" }
                if ownReply.contains(where: { $0.role == "assistant" }) { return true }
            }
        }
        guard newUsers.count == 1, let sent = newUsers.first,
              sent.content == text, Set(sent.attachmentPaths) == attachmentPaths,
              let sentIndex = sent.sourceIndex else { return false }
        if allowEmptyReply && fresh.last?.id == sent.id { return true }
        guard let last = fresh.last, last.role == "assistant",
              let replyIndex = last.sourceIndex, replyIndex > sentIndex else { return false }
        return true
    }
}

struct HistoryContentSettlement: Codable, Equatable, Sendable {
    let historyEnd: Int
    let coveredFrom: Int
    let coveredTo: Int
    let userMessageID: String
    let userSourceIndex: Int
    let replyMessageID: String
    let replySourceIndex: Int
}

enum ChatFinalHistoryGate {
    static func canReplace(_ snapshot: ChatSnapshot, sessionID: String,
                           receipt: ActiveTurnRecovery?,
                           streamedAssistantPresent: Bool,
                           expectedRunID: String? = nil) -> Bool {
        guard snapshot.sessionID == sessionID, !snapshot.readOnly,
              snapshot.activeRunEvidence == .absent else { return false }
        guard streamedAssistantPresent else { return true }
        if let expectedRunID, receipt?.runID != expectedRunID { return false }
        return receipt?.confirmsCompletion(in: snapshot) == true
    }
}

private func streamErrorDescription(_ data: String) -> String {
    var raw = data
    if let payload = (try? JSONSerialization.jsonObject(with: Data(data.utf8))) as? [String: Any] {
        let nested = payload["error"] as? [String: Any]
        var parts: [String] = []
        for value in [payload["label"], payload["message"], payload["error"] as? String,
                      nested?["message"], payload["hint"]] {
            if let text = value as? String, !text.isEmpty, !parts.contains(text) { parts.append(text) }
        }
        raw = parts.joined(separator: " ")
    }
    return HermesErrorPresentation.sanitizedServerMessage(
        raw, fallback: "回复失败，请稍后重试。")
}

struct ChatTranscript: Codable, Sendable {
    private(set) var transcriptRevision: UInt64 = 0
    private(set) var transcriptStructureRevision: UInt64 = 0
    private(set) var transcriptStructureID: UUID? = UUID()
    var messages: [ChatMessage] {
        get { storage.messages }
        set {
            storage.messages = newValue
            if !updatingStreamingTail {
                transcriptRevision &+= 1
                transcriptStructureRevision &+= 1
                transcriptStructureID = UUID()
            }
        }
        _modify {
            var value = storage.messages
            storage.messages = []
            yield &value
            storage.messages = value
            if !updatingStreamingTail {
                transcriptRevision &+= 1
                transcriptStructureRevision &+= 1
                transcriptStructureID = UUID()
            }
        }
    }
    var tools: [ChatTool] {
        get { storage.tools }
        set {
            storage.tools = newValue
            transcriptRevision &+= 1
            transcriptStructureRevision &+= 1
            transcriptStructureID = UUID()
        }
        _modify {
            var value = storage.tools
            storage.tools = []
            yield &value
            storage.tools = value
            transcriptRevision &+= 1
            transcriptStructureRevision &+= 1
            transcriptStructureID = UUID()
        }
    }
    var notices: [ChatNotice] {
        get { storage.notices }
        set {
            storage.notices = newValue
            transcriptRevision &+= 1
            transcriptStructureRevision &+= 1
            transcriptStructureID = UUID()
        }
        _modify {
            var value = storage.notices
            storage.notices = []
            yield &value
            storage.notices = value
            transcriptRevision &+= 1
            transcriptStructureRevision &+= 1
            transcriptStructureID = UUID()
        }
    }
    var usage: ChatUsage? {
        get { storage.usage }
        set { storage.usage = newValue }
    }
    var contextStatus: String? {
        get { storage.contextStatus }
        set { storage.contextStatus = newValue }
    }
    var reasoning: String {
        get { storage.reasoning }
        set { storage.reasoning = newValue }
    }
    var terminal: Bool {
        get { storage.terminal }
        set { storage.terminal = newValue }
    }
    var failure: String? {
        get { storage.failure }
        set { storage.failure = newValue }
    }
    var notice: String? {
        get { storage.notice }
        set { storage.notice = newValue }
    }
    var lastEventID: String? {
        get { storage.lastEventID }
        set { storage.lastEventID = newValue }
    }

    private struct Storage: Codable, Sendable {
        var messages: [ChatMessage] = []
        var tools: [ChatTool] = []
        var notices: [ChatNotice] = []
        var usage: ChatUsage?
        var contextStatus: String?
        var reasoning: String = ""
        var terminal: Bool = false
        var failure: String?
        var notice: String?
        var lastEventID: String?
    }
    private var storage = Storage()
    private var streamingMessageID: String?
    private var streamingMessageIndex: Int?
    private var pendingWhitespace = ""
    private var seenEventIDs: Set<String> = []
    private var approvalRequestID: String?
    private var updatingStreamingTail = false

    func exceedsCheckpointPayloadBudget(_ limit: Int) -> Bool {
        guard limit >= 0 else { return true }
        var remaining = limit
        func consume(_ value: String) -> Bool {
            let count = value.utf8.count
            guard count <= remaining else { return false }
            remaining -= count
            return true
        }
        guard consume(reasoning) else { return true }
        for message in messages {
            guard consume(message.content) else { return true }
        }
        for tool in tools {
            guard consume(tool.args), consume(tool.result) else { return true }
        }
        return false
    }

    func canResume(at cursor: String) -> Bool {
        !terminal && !cursor.isEmpty && lastEventID == cursor && seenEventIDs.contains(cursor) &&
            (streamingMessageID == nil || messages.contains { $0.id == streamingMessageID })
    }

    func canPersistCheckpoint(at cursor: String, maxBytes: Int) -> Bool {
        guard !terminal, !cursor.isEmpty, lastEventID == cursor,
              seenEventIDs.contains(cursor), maxBytes >= 0 else { return false }
        var remaining = maxBytes
        func consume(_ value: String) -> Bool {
            let count = value.utf8.count
            guard count <= remaining else { return false }
            remaining -= count
            return true
        }
        guard consume(reasoning) else { return false }
        var streamingMessageFound = streamingMessageID == nil
        for message in messages {
            if message.id == streamingMessageID { streamingMessageFound = true }
            guard consume(message.content) else { return false }
        }
        guard streamingMessageFound else { return false }
        for tool in tools {
            guard consume(tool.args), consume(tool.result) else { return false }
        }
        return true
    }

    mutating func apply(_ frame: SSEFrame) throws {
        defer { transcriptRevision &+= 1 }
        if let id = frame.id, !id.isEmpty, seenEventIDs.contains(id) { return }
        if terminal {
            if let id = frame.id {
                lastEventID = id
                if !id.isEmpty { seenEventIDs.insert(id) }
            }
            return
        }
        switch frame.event {
        case "context_status":
            if let payload = try JSONSerialization.jsonObject(with: Data(frame.data.utf8)) as? [String: Any],
               let prefill = payload["prefill"] as? [String: Any] {
                contextStatus = prefill["status"] as? String
            }
        case "token", "reasoning":
            let text: String
            if let mapped = frame.mappedText {
                text = mapped
            } else if let fast = FastJSONObject.string(frame.data, key: "text") {
                text = fast
            } else if let payload = try? JSONSerialization.jsonObject(with: Data(frame.data.utf8))
                        as? [String: Any],
                      let decoded = payload["text"] as? String {
                text = decoded
            } else {
                throw ChatCoreError.malformed("\(frame.event) requires text")
            }
            if frame.event == "reasoning" {
                reasoning += text
            } else if !text.isEmpty {
                if let id = streamingMessageID {
                    if let cached = streamingMessageIndex, cached >= 0, cached < messages.count,
                       messages[cached].id == id {
                        appendStreamingText(text, at: cached)
                    } else if let index = messages.firstIndex(where: { $0.id == id }) {
                        streamingMessageIndex = index
                        appendStreamingText(text, at: index)
                    } else {
                        streamingMessageID = nil
                        streamingMessageIndex = nil
                        pendingWhitespace += text
                    }
                } else if !ChatRenderableText.hasVisibleContent(text) {
                    pendingWhitespace += text
                } else {
                    let id = "streaming:\(UUID().uuidString)"
                    streamingMessageID = id
                    messages.append(ChatMessage(id: id, role: "assistant", content: pendingWhitespace + text, timestamp: Date().timeIntervalSince1970))
                    streamingMessageIndex = messages.count - 1
                    pendingWhitespace = ""
                }
            }
        case "tool", "tool_complete":
            guard let payload = try JSONSerialization.jsonObject(with: Data(frame.data.utf8)) as? [String: Any],
                  let name = payload["name"] as? String, !name.isEmpty else {
                throw ChatCoreError.malformed("\(frame.event) requires name")
            }
            let explicitID = payload["tid"] as? String
            let complete = frame.event == "tool_complete"
            if !complete {
                streamingMessageID = nil
                streamingMessageIndex = nil
                pendingWhitespace = "" // A tool boundary ends this text segment.
            }
            let index: Int?
            if let id = explicitID {
                index = tools.firstIndex(where: { $0.id == id })
            } else if complete {
                let candidates = tools.indices.filter {
                    tools[$0].name == name && !tools[$0].done
                }
                index = candidates.count == 1 ? candidates[0] : nil
            } else {
                index = nil
            }
            let args = displayValue(payload["args"])
            if let index {
                tools[index].name = name
                if !args.isEmpty && args != "{}" { tools[index].args = args }
                if let preview = payload["preview"], !(preview is NSNull) {
                    tools[index].result = displayValue(preview)
                }
                tools[index].done = tools[index].done || complete
                tools[index].isError = tools[index].isError || (payload["is_error"] as? Bool ?? false)
            } else {
                let anchor = messages.last(where: { $0.role == "user" })?.id ?? messages.last?.id
                tools.append(ChatTool(id: explicitID ?? "stream-tool:\(UUID().uuidString)", name: name,
                                      args: args, result: displayValue(payload["preview"]), done: complete,
                                      isError: payload["is_error"] as? Bool ?? false,
                                      afterMessageID: anchor))
            }
        case "replay_truncated":
            if notice == nil {
                notice = "暂时无法接续这次回复，请同步消息。"
            }
        case "approval", "clarify":
            let payload = (try? JSONSerialization.jsonObject(with: Data(frame.data.utf8))) as? [String: Any] ?? [:]
            approvalRequestID = frame.event == "approval" ? payload["request_id"] as? String : nil
            let detail = payload["question"] as? String ?? payload["description"] as? String
                ?? payload["message"] as? String ?? "暂时无法读取请求详情。"
            notice = "\(frame.event == "approval" ? "需要审批" : "需要澄清")：\(detail)"
        case "approval_resolved":
            if let payload = (try? JSONSerialization.jsonObject(with: Data(frame.data.utf8))) as? [String: Any],
               let requestID = payload["request_id"] as? String, !requestID.isEmpty,
               requestID == approvalRequestID {
                notice = nil
                approvalRequestID = nil
            }
        case "done":
            if let payload = try? JSONSerialization.jsonObject(with: Data(frame.data.utf8)) as? [String: Any],
               let counters = payload["usage"] as? [String: Any] {
                usage = ChatUsage(fields: counters)
            }
            let snapshot = try ChatSnapshot(data: Data(frame.data.utf8))
            messages = snapshot.messages
            tools = snapshot.tools
            streamingMessageID = nil
            streamingMessageIndex = nil
            terminal = true
        case "cancel", "stream_end":
            if frame.event == "cancel" {
                notice = "服务端已取消本轮。"
                let message = (try? JSONSerialization.jsonObject(with: Data(frame.data.utf8)))
                    .flatMap { $0 as? [String: Any] }?["message"] as? String
                appendNotice(message == "interrupted" ? .interrupted : .cancelled,
                             "回复已停止。", id: frame.id)
            }
            if frame.event == "stream_end",
               let payload = (try? JSONSerialization.jsonObject(with: Data(frame.data.utf8))) as? [String: Any] {
                if let counters = payload["usage"] as? [String: Any] {
                    usage = ChatUsage(fields: counters)
                }
                if let status = payload["status"] as? String,
                   ["failed", "error"].contains(status.lowercased()) {
                    failure = "回复以 \(status) 结束。"
                    appendNotice(.failed, "回复以 \(status) 结束。", id: frame.id)
                } else if let status = payload["status"] as? String,
                          status.lowercased() == "work_limit" {
                    appendNotice(.workLimit, "本轮已到服务端预算上限，回复到此为止。", id: frame.id)
                } else if let status = payload["status"] as? String,
                          status.lowercased() == "unknown" {
                    appendNotice(.failed, "服务端未返回明确的完成状态，本轮可能不完整。", id: frame.id)
                }
            }
            streamingMessageID = nil
            streamingMessageIndex = nil
            terminal = true
        case "apperror", "error":
            let description = streamErrorDescription(frame.data)
            failure = description
            appendNotice(.failed, description, id: frame.id)
            streamingMessageID = nil
            streamingMessageIndex = nil
            terminal = true
        default: break
        }
        if let id = frame.id {
            lastEventID = id
            if !id.isEmpty { seenEventIDs.insert(id) }
        }
    }

    mutating func adoptTailOnly(from source: ChatTranscript) -> Bool {
        guard let current = messages.last,
              let incoming = source.messages.last,
              current.id == incoming.id,
              current.role == incoming.role,
              current.sourceIndex == incoming.sourceIndex,
              current.timestamp == incoming.timestamp,
              current.attachmentPaths == incoming.attachmentPaths,
              current.displayKind == incoming.displayKind else { return false }
        transcriptRevision &+= 1
        storage.messages[storage.messages.count - 1] = incoming
        storage.usage = source.storage.usage
        storage.contextStatus = source.storage.contextStatus
        storage.reasoning = source.storage.reasoning
        storage.terminal = source.storage.terminal
        storage.failure = source.storage.failure
        storage.notice = source.storage.notice
        storage.lastEventID = source.storage.lastEventID
        return true
    }

    private mutating func appendNotice(_ kind: ChatNoticeKind, _ message: String, id: String?) {
        notices.append(ChatNotice(id: id ?? "notice-\(kind.rawValue)-\(UUID().uuidString)",
                                  kind: kind, message: message,
                                  timestamp: Date().timeIntervalSince1970))
    }

    private mutating func appendStreamingText(_ text: String, at index: Int) {
        updatingStreamingTail = true
        defer { updatingStreamingTail = false }
        messages[index].content += text
    }

    mutating func appendStopNotice() {
        guard !notices.contains(where: { $0.kind == .stopped }) else { return }
        appendNotice(.stopped, "你已停止本轮回复。", id: nil)
    }
}

struct AttachmentTransferProgress: Sendable, Equatable {
    let receivedBytes: Int
    let expectedBytes: Int?

    var fraction: Double? {
        guard let expectedBytes else { return nil }
        guard expectedBytes > 0 else { return 1 }
        return min(1, max(0, Double(receivedBytes) / Double(expectedBytes)))
    }
}

final class AttachmentUploadProgressRelay: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [Int: @Sendable (AttachmentTransferProgress) -> Void] = [:]
    private var expected: [Int: Int] = [:]

    func register(_ task: URLSessionTask, expectedBytes: Int,
                  handler: @escaping @Sendable (AttachmentTransferProgress) -> Void) {
        lock.lock()
        handlers[task.taskIdentifier] = handler
        expected[task.taskIdentifier] = expectedBytes
        lock.unlock()
    }

    func unregister(_ task: URLSessionTask) {
        lock.lock()
        handlers.removeValue(forKey: task.taskIdentifier)
        expected.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        lock.lock()
        let handler = handlers[task.taskIdentifier]
        let fallback = expected[task.taskIdentifier]
        lock.unlock()
        guard let handler else { return }
        let total = totalBytesExpectedToSend > 0 ? Int(totalBytesExpectedToSend) : fallback
        handler(AttachmentTransferProgress(receivedBytes: Int(totalBytesSent), expectedBytes: total))
    }
}

enum AttachmentUploadTransport {
    private final class UploadCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var completion: UploadCompletion?
        func install(_ value: UploadCompletion) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !cancelled else { return false }
            completion = value
            return true
        }
        func cancel() {
            lock.lock()
            cancelled = true
            let value = completion
            lock.unlock()
            value?.cancel()
        }
    }

    static func send(_ request: URLRequest,
                     session: URLSession,
                     relay: AttachmentUploadProgressRelay,
                     onProgress: (@Sendable (AttachmentTransferProgress) -> Void)?)
        async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let expected = request.httpBody?.count ?? 0
        let cancellation = UploadCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                if let onProgress, expected > 0 {
                    relay.register(task, expectedBytes: expected, handler: onProgress)
                }
                let box = UploadCompletion(relay: relay, task: task, continuation: continuation)
                task.delegate = box
                if cancellation.install(box) {
                    task.resume()
                } else {
                    box.cancel()
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private final class UploadCompletion: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let relay: AttachmentUploadProgressRelay
        private let task: URLSessionDataTask
        private var continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
        private var body = Data()
        private var response: HTTPURLResponse?
        private let lock = NSLock()

        init(relay: AttachmentUploadProgressRelay, task: URLSessionDataTask,
             continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>) {
            self.relay = relay
            self.task = task
            self.continuation = continuation
        }

        func cancel() {
            task.cancel()
            relay.unregister(task)
            take()?.resume(throwing: CancellationError())
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        private func take() -> CheckedContinuation<(Data, HTTPURLResponse), Error>? {
            lock.lock(); defer { lock.unlock() }
            let value = continuation
            continuation = nil
            return value
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didSendBodyData bytesSent: Int64,
                        totalBytesSent: Int64,
                        totalBytesExpectedToSend: Int64) {
            relay.urlSession(session, task: task, didSendBodyData: bytesSent,
                             totalBytesSent: totalBytesSent,
                             totalBytesExpectedToSend: totalBytesExpectedToSend)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            lock.lock()
            self.response = response as? HTTPURLResponse
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock(); body.append(data); lock.unlock()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            relay.unregister(task)
            let http: HTTPURLResponse?
            let payload: Data
            lock.lock(); http = response; payload = body; lock.unlock()
            guard let continuation = take() else { return }
            if let error {
                continuation.resume(throwing: error)
            } else if let http {
                continuation.resume(returning: (payload, http))
            } else {
                continuation.resume(throwing: URLError(.badServerResponse))
            }
        }
    }
}
