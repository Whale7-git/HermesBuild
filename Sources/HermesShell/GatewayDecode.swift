import Foundation
import CoreFoundation

enum GatewayDecodeError: Error, LocalizedError, Equatable {
    case notObject(String)
    case missingArray(String)
    case malformed(String)
    case missingSessionID
    case server(String)

    var errorDescription: String? {
        switch self {
        case .notObject(let what): return "\(what)不是 JSON 对象"
        case .missingArray(let what): return "\(what)缺少数组字段"
        case .malformed(let detail): return "网关数据格式异常：\(detail)"
        case .missingSessionID: return "网关消息响应里没有 session_id"
        case .server(let detail): return detail
        }
    }
}

extension GatewayDecodeError: HermesErrorPresentationProviding {
    var userFacingMessage: String {
        switch self {
        case .server(let detail):
            return HermesErrorPresentation.sanitizedServerMessage(detail)
        default:
            return HermesErrorPresentation.unreadableServerData
        }
    }

    var diagnosticCategory: String {
        switch self {
        case .notObject: return "gateway-decode:not-object"
        case .missingArray: return "gateway-decode:missing-array"
        case .malformed: return "gateway-decode:malformed"
        case .missingSessionID: return "gateway-decode:missing-session-id"
        case .server: return "gateway-decode:server"
        }
    }
}

enum GatewayDecode {

    // MARK: - 1) 会话列表

    static func sessions(_ data: Data) throws -> [SessionSummary] {
        try sessions(root: GatewayJSON.root(data, what: "会话列表"))
    }

    static func sessions(root: [String: Any]) throws -> [SessionSummary] {
        if let error = root["error"], !(error is NSNull) {
            throw GatewayDecodeError.server(GatewayJSON.string(error) ?? "会话列表读取失败")
        }
        guard let list = root["data"] as? [Any] else {
            throw GatewayDecodeError.missingArray("会话列表 data")
        }

        var result: [SessionSummary] = []
        result.reserveCapacity(list.count)
        for raw in list {
            guard let row = raw as? [String: Any] else { continue }
            guard let id = gatewayIdentifier(row["id"]) else { continue }
            if gatewayBool(row["is_internal_child"]) == true { continue }
            if gatewayBool(row["hidden"]) == true { continue }

            let startedAt = gatewayNumber(row["started_at"])
            result.append(SessionSummary(
                sessionId: id,
                title: GatewayJSON.string(row["title"]),
                updatedAt: gatewayNumber(row["last_active"]) ?? startedAt,
                createdAt: startedAt,
                messageCount: gatewayInt(row["message_count"]),
                profile: nil,
                source: GatewayJSON.string(row["source"]),
                archived: gatewayBool(row["archived"]),
                pinned: gatewayBool(row["pinned"]),
                preview: GatewayJSON.string(row["preview"]),
                isStreaming: nil,
                model: GatewayJSON.string(row["model"]),
                workspace: nil))
        }
        return result
    }

    static func pendingControlSnapshot(from root: [String: Any]) -> GatewayPendingControlSnapshot? {
        guard let raw = root["pending_controls"] else { return nil }
        guard let controls = raw as? [[String: Any]] else {
            return GatewayPendingControlSnapshot(frames: [], hasIncompleteControl: true)
        }

        func nonempty(_ value: Any?) -> String? {
            guard let value = value as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        func integer(_ value: Any?) -> Int? {
            guard let number = value as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let double = number.doubleValue
            guard double.isFinite, double >= 0,
                  double.rounded(.towardZero) == double,
                  let result = Int(exactly: number.int64Value),
                  Double(result) == double else { return nil }
            return result
        }

        var frames: [SSEFrame] = []
        var incomplete = false
        var seenPromptIDs = Set<String>()
        for control in controls {
            guard let kind = nonempty(control["kind"]),
                  let promptID = nonempty(control["prompt_id"]),
                  seenPromptIDs.insert(promptID).inserted,
                  let generation = integer(control["execution_generation"]) else {
                incomplete = true
                continue
            }

            var body: [String: Any]
            switch kind.lowercased() {
            case "approval":
                let detail = nonempty(control["description"])
                    ?? nonempty(control["command"]) ?? nonempty(control["tool"])
                let allowed: Set<String> = ["once", "deny", "reject", "cancel"]
                let choices = ((control["choices"] as? [Any])?.compactMap { $0 as? String } ?? [])
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && allowed.contains($0.lowercased()) }
                guard let detail, !choices.isEmpty else {
                    incomplete = true
                    continue
                }
                body = [
                    "event": "approval.request",
                    "request_id": promptID,
                    "execution_generation": generation,
                    "description": detail,
                    "choices": choices
                ]
                if let command = nonempty(control["command"]) { body["command"] = command }
            case "clarify":
                let question = nonempty(control["question"])
                    ?? nonempty(control["description"]) ?? nonempty(control["message"])
                guard let question else {
                    incomplete = true
                    continue
                }
                let choices = ((control["choices"] as? [Any])?.compactMap { $0 as? String } ?? [])
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                body = [
                    "event": "clarify.request",
                    "prompt_id": promptID,
                    "execution_generation": generation,
                    "question": question,
                    "choices": choices
                ]
                if let multi = control["multi_select"] as? Bool { body["multi_select"] = multi }
            default:
                incomplete = true
                continue
            }

            let mapped = GatewayEventMap.map(SSEFrame(event: "message", data: "", id: nil), body: body)
            guard mapped.count == 1 else {
                incomplete = true
                continue
            }
            frames.append(mapped[0])
        }
        return GatewayPendingControlSnapshot(frames: frames, hasIncompleteControl: incomplete)
    }

    // MARK: - 2) 会话消息 → ChatSnapshot

    static func snapshot(_ data: Data, offset: Int, activeRunID: String? = nil,
                         requestedSessionID: String? = nil,
                         runStatusUnknown: Bool = false,
                         pendingControls: GatewayPendingControlSnapshot? = nil,
                         unavailableRunID: String? = nil) throws -> ChatSnapshot {
        let root = try GatewayJSON.root(data, what: "会话消息")
        if let error = root["error"], !(error is NSNull) {
            throw GatewayDecodeError.server(GatewayJSON.string(error) ?? "会话消息读取失败")
        }
        guard let list = root["data"] as? [Any] else {
            throw GatewayDecodeError.missingArray("会话消息 data")
        }
        let offset = max(0, offset)
        var sessionID = gatewayIdentifier(root["session_id"])
        let serverActiveRunID = gatewayIdentifier(root["active_stream_id"])
            ?? gatewayIdentifier(root["active_run_id"])

        var rows: [[String: Any]] = []
        rows.reserveCapacity(list.count)
        var pendingCalls: [String: [String]] = [:]
        var issuedCallCounts: [String: Int] = [:]

        for raw in list {
            guard let row = raw as? [String: Any] else { continue }
            if sessionID == nil { sessionID = gatewayIdentifier(row["session_id"]) }

            let role = GatewayJSON.string(row["role"])?.lowercased() ?? ""
            guard !role.isEmpty else { continue }

            var out: [String: Any] = ["role": role]
            if let messageID = gatewayIdentifier(row["id"]) ?? gatewayIdentifier(row["message_id"]) {
                out["id"] = messageID
            }
            if let content = row["content"], !(content is NSNull) { out["content"] = content }
            if let timestamp = gatewayNumber(row["timestamp"]) { out["timestamp"] = timestamp }
            if let attachments = row["attachments"], !(attachments is NSNull) {
                out["attachments"] = attachments
            }
            if let kind = GatewayJSON.string(row["display_kind"]) { out["display_kind"] = kind }

            if role == "assistant" {
                pendingCalls.removeAll(keepingCapacity: true)
                issuedCallCounts.removeAll(keepingCapacity: true)
            }

            if role == "assistant", let calls = row["tool_calls"] as? [Any], !calls.isEmpty {
                let rowKey = out["id"] as? String ?? "\(offset + rows.count)"
                var normalized: [[String: Any]] = []
                normalized.reserveCapacity(calls.count)
                for (callIndex, rawCall) in calls.enumerated() {
                    guard let call = rawCall as? [String: Any] else { continue }
                    let function = call["function"] as? [String: Any] ?? [:]
                    let name = GatewayJSON.string(function["name"])
                        ?? GatewayJSON.string(call["name"]) ?? "Tool"
                    let args = gatewayArguments(function["arguments"] ?? call["args"])
                    let callID = gatewayIdentifier(call["id"])
                        ?? gatewayIdentifier(call["tool_call_id"])
                        ?? gatewayIdentifier(call["tid"])
                        ?? "\(rowKey):call:\(callIndex)"
                    normalized.append([
                        "id": callID,
                        "tid": callID,
                        "name": name,
                        "args": args,
                        "function": ["name": name, "arguments": args]
                    ])
                    pendingCalls[name, default: []].append(callID)
                    issuedCallCounts[name, default: 0] += 1
                }
                if !normalized.isEmpty { out["tool_calls"] = normalized }
            }

            if role == "tool" {
                let name = GatewayJSON.string(row["tool_name"]) ?? GatewayJSON.string(row["name"])
                var callID = gatewayIdentifier(row["tool_call_id"]) ?? gatewayIdentifier(row["tid"])
                var unlinked = false
                if let explicitID = callID, let name {
                    pendingCalls[name]?.removeAll { $0 == explicitID }
                }
                if callID == nil, let name {
                    if issuedCallCounts[name, default: 0] > 1 {
                        unlinked = true
                    } else if var queue = pendingCalls[name], !queue.isEmpty {
                        callID = queue.removeFirst()
                        pendingCalls[name] = queue
                    }
                }
                if let callID {
                    out["tool_call_id"] = callID
                    out["tid"] = callID
                }
                if let name {
                    out["name"] = unlinked ? "\(name)（未能关联）" : name
                }
                if let result = row["result"], !(result is NSNull) { out["result"] = result }
                if let isError = row["is_error"] as? Bool { out["is_error"] = isError }
            }

            rows.append(out)
        }

        guard let sessionID, !sessionID.isEmpty else {
            throw GatewayDecodeError.missingSessionID
        }

        if let requestedSessionID, !requestedSessionID.isEmpty,
           requestedSessionID != sessionID {
            throw GatewayDecodeError.malformed(
                "会话身份不一致：请求 \(requestedSessionID)，服务端返回 \(sessionID)")
        }

        var session: [String: Any] = [
            "session_id": sessionID,
            "_messages_offset": offset,
            "messages": rows,
            "tool_calls": [] as [Any]
        ]
        if let active = activeRunID ?? serverActiveRunID {
            session["active_stream_id"] = active
        }
        if let model = GatewayJSON.string(root["model"]), !model.isEmpty { session["model"] = model }
        if let provider = GatewayJSON.string(root["model_provider"]), !provider.isEmpty {
            session["model_provider"] = provider
        }

        let assembled = try JSONSerialization.data(withJSONObject: ["session": session])
        return try ChatSnapshot(data: assembled,
                                runStatusUnknown: runStatusUnknown && serverActiveRunID == nil,
                                gatewayPendingControls: pendingControls, unavailableRunID: unavailableRunID)
    }

    // MARK: - 3) 模型目录占位判定

    static func isPlaceholderModelCatalog(_ data: Data) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [Any] else {
            return true
        }
        guard list.count == 1,
              let entry = list.first as? [String: Any],
              let id = GatewayJSON.string(entry["id"])?.trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            return false
        }
        return id.lowercased() == "hermes-agent"
    }
}

// MARK: - 宽松取值

enum GatewayJSON {
    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func root(_ data: Data, what: String) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            throw GatewayDecodeError.malformed("\(what)不是合法 JSON")
        }
        guard let root = object as? [String: Any] else {
            throw GatewayDecodeError.notObject(what)
        }
        return root
    }

    static func string(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }
}

func gatewayIdentifier(_ value: Any?) -> String? {
    guard let value, !(value is NSNull) else { return nil }
    if let text = value as? String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
    if let number = value as? NSNumber {
        let double = number.doubleValue
        if double.isFinite, double.rounded() == double, double.magnitude < 9.2e18 {
            return String(number.int64Value)
        }
        return number.stringValue
    }
    return nil
}

private func gatewayNumber(_ value: Any?) -> Double? {
    guard let value, !(value is NSNull) else { return nil }
    if let double = value as? Double { return double.isFinite ? double : nil }
    if let number = value as? NSNumber {
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }
    if let text = value as? String, let double = Double(text) { return double.isFinite ? double : nil }
    return nil
}

private func gatewayInt(_ value: Any?) -> Int? {
    guard let double = gatewayNumber(value), double.magnitude <= 1_000_000_000_000_000 else { return nil }
    return Int(double)
}

private func gatewayBool(_ value: Any?) -> Bool? {
    guard let value, !(value is NSNull) else { return nil }
    if let flag = value as? Bool { return flag }
    if let text = value as? String {
        switch text.lowercased() {
        case "true", "1", "yes": return true
        case "false", "0", "no": return false
        default: return nil
        }
    }
    if let number = value as? NSNumber { return number.intValue != 0 }
    return nil
}

private func gatewayArguments(_ value: Any?) -> String {
    guard let value, !(value is NSNull) else { return "" }
    if let text = value as? String { return text }
    guard let data = try? JSONSerialization.data(withJSONObject: value,
                                                 options: [.sortedKeys, .fragmentsAllowed]),
          let text = String(data: data, encoding: .utf8) else { return "" }
    return text
}
