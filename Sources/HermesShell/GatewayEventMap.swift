import Foundation

enum GatewayEventMap {
    struct TransportFrame {
        let rawName: String
        let mapped: [SSEFrame]
        let runID: String?
        let sessionID: String?
        let terminalOutput: String?
    }

    static func map(_ frame: SSEFrame) -> [SSEFrame] {
        if let fast = fastTextFrames(frame) { return fast }
        guard let body = object(from: frame.data) else { return [] }
        return mapped(frame, body: body)
    }

    static func map(_ frame: SSEFrame, body: [String: Any]) -> [SSEFrame] {
        mapped(frame, body: body)
    }

    static func transportFrame(_ frame: SSEFrame) -> TransportFrame {
        if let fields = FastJSONObject.scalarObject(frame.data) {
            let name = rawEventName(of: frame, jsonName: fields.string("event"))
            if let mapped = fastTextFrames(frame, fields: fields, wirePayload: false) {
                return TransportFrame(rawName: name, mapped: mapped,
                    runID: fields.identity("run_id"),
                    sessionID: fields.identity("session_id"),
                    terminalOutput: nil)
            }
        }

        guard let body = object(from: frame.data) else {
            return TransportFrame(rawName: rawEventName(of: frame),
                mapped: [], runID: nil, sessionID: nil, terminalOutput: nil)
        }
        let name = rawEventName(of: frame, jsonName: body["event"] as? String)
        return TransportFrame(rawName: name, mapped: mapped(frame, body: body),
            runID: body["run_id"].map { $0 as? String ?? "" },
            sessionID: body["session_id"].map { $0 as? String ?? "" },
            terminalOutput: (body["output"] as? String).flatMap { $0.isEmpty ? nil : $0 })
    }

    private static func mapped(_ frame: SSEFrame, body: [String: Any]) -> [SSEFrame] {
        let name = eventName(json: body["event"] as? String,
            sse: frame.event.lowercased() == "message" ? nil : frame.event)
        guard !name.isEmpty, name != "message" else { return [] }

        switch name {
        case "message.delta":
            guard let delta = text(body["delta"]) else { return [] }
            return emitText("token", delta, id: frame.id)

        case "message.interim":
            guard boolean(body["already_streamed"]) != true else { return [] }
            guard let interim = text(body["text"]) ?? text(body["interim"]) else { return [] }
            return emitText("token", interim, id: frame.id)

        case "reasoning.available":
            guard let reasoning = text(body["text"]) else { return [] }
            return emitText("reasoning", reasoning, id: frame.id)

        case "tool.started":
            guard let tool = toolName(body) else { return [] }
            var payload: [String: Any] = ["name": tool]
            if let tid = toolCallID(body) { payload["tid"] = tid }
            if let preview = text(body["preview"]) { payload["preview"] = preview }
            if let args = body["args"], !(args is NSNull) { payload["args"] = args }
            return emit("tool", payload, id: frame.id)

        case "tool.completed":
            guard let tool = toolName(body) else { return [] }
            var payload: [String: Any] = [
                "name": tool,
                "is_error": boolean(body["error"]) ?? false
            ]
            if let tid = toolCallID(body) { payload["tid"] = tid }
            if let preview = text(body["preview"]) ?? text(body["result"]) ?? text(body["output"]) {
                payload["preview"] = preview
            }
            return emit("tool_complete", payload, id: frame.id)

        case "run.completed":
            return completed(body, id: frame.id)

        case "run.interrupted", "run.cancelled":
            var payload: [String: Any] = ["message": name == "run.interrupted" ? "interrupted" : "cancelled"]
            if let output = body["output"] as? String { payload["output"] = output }
            return emit("cancel", payload, id: frame.id)

        case "run.failed":
            var payload: [String: Any] = ["message": text(body["error"]) ?? "回复任务失败", "status": "failed"]
            if let output = body["output"] as? String { payload["output"] = output }
            return emit("apperror", payload, id: frame.id)

        case "approval.responded":
            var payload: [String: Any] = [:]
            if let requestID = text(body["request_id"]) { payload["request_id"] = requestID }
            return emit("approval_resolved", payload, id: frame.id)

        case "replay.truncated":
            return emit("replay_truncated",
                        ["message": "较早的回复内容暂未载入，请刷新会话查看完整内容。"], id: nil)

        case "approval.request":
            let detail = text(body["description"]) ?? text(body["command"]) ?? text(body["tool"])
            guard let detail, !detail.isEmpty else { return [] }
            var payload: [String: Any] = ["message": detail]
            if let choices = body["choices"] as? [Any] {
                let allowed: Set<String> = ["once", "deny", "reject", "cancel"]
                let usable = choices.compactMap { text($0) }
                    .filter { !$0.isEmpty && allowed.contains($0.lowercased()) }
                if !usable.isEmpty { payload["choices"] = usable }
            }
            payload.merge(controlIdentity(body, requestKeys: ["prompt_id", "request_id"])) {
                _, new in new
            }
            if let command = text(body["command"]), !command.isEmpty, command != detail {
                payload["command"] = command
            }
            return emit("approval", payload, id: frame.id)

        case "clarify.request":
            let question = text(body["question"]) ?? text(body["description"]) ?? text(body["message"])
            guard let question, !question.isEmpty else { return [] }
            var payload: [String: Any] = ["message": question, "question": question]
            if let choices = body["choices"] as? [Any] {
                let usable = choices.compactMap { text($0) }.filter { !$0.isEmpty }
                if !usable.isEmpty { payload["choices"] = usable }
            }
            payload.merge(controlIdentity(body, requestKeys: ["prompt_id"])) { _, new in new }
            if let multi = body["multi_select"] as? Bool {
                payload["multi_select"] = multi
            }
            return emit("clarify", payload, id: frame.id)

        case "clarify.settled":
            var payload: [String: Any] = [:]
            if let requestID = text(body["prompt_id"]) { payload["request_id"] = requestID }
            return emit("clarify_resolved", payload, id: frame.id)

        case "approval.settled":
            var payload: [String: Any] = [:]
            if let requestID = text(body["request_id"]) ?? text(body["prompt_id"]) {
                payload["request_id"] = requestID
            }
            return emit("approval_resolved", payload, id: frame.id)

        case "error":
            let message = text(body["message"]) ?? text(body["error"]) ?? text(body["detail"]) ?? "Stream error"
            return emit("apperror", ["message": message], id: frame.id)

        case "run.started", "message.started", "done",
             "run.steered", "run.stopping":
            return []

        default:
            return []
        }
    }

    static func rawEventName(of frame: SSEFrame) -> String {
        let jsonName = FastJSONObject.scalarObject(frame.data).flatMap { $0.string("event") }
            ?? object(from: frame.data)?["event"] as? String
        return rawEventName(of: frame, jsonName: jsonName)
    }

    private static func rawEventName(of frame: SSEFrame, jsonName: String?) -> String {
        return eventName(json: jsonName,
            sse: frame.event.lowercased() == "message" ? nil : frame.event)
    }
}

private extension Dictionary where Key == String, Value == FastJSONObject.Value {
    func string(_ key: String) -> String? {
        guard case .string(let value)? = self[key] else { return nil }
        return value
    }

    func identity(_ key: String) -> String? {
        guard let value = self[key] else { return nil }
        if case .string(let string) = value, !string.isEmpty { return string }
        return "\0"
    }
}

// MARK: - run.completed

extension GatewayEventMap {

    fileprivate static func completed(_ body: [String: Any], id: String?) -> [SSEFrame] {
        let output = text(body["output"]) ?? text(body["text"]) ?? ""
        let partial = boolean(body["partial"]) ?? false
        let interrupted = boolean(body["interrupted"]) ?? false
        var usage: Any? = body["usage"]
        if usage is NSNull { usage = nil }

        if partial || interrupted {
            var payload: [String: Any] = ["status": "interrupted"]
            payload["message"] = interrupted ? "interrupted" : "partial"
            if !output.isEmpty { payload["output"] = output }
            if let usage { payload["usage"] = usage }
            return emit("cancel", payload, id: id)
        }

        let completedFlag = body["completed"] as? Bool
        if completedFlag == false {
            var payload: [String: Any] = ["status": "work_limit"]
            if !output.isEmpty { payload["output"] = output }
            if let usage { payload["usage"] = usage }
            return emit("stream_end", payload, id: id)
        }
        if completedFlag == nil {
            var payload: [String: Any] = ["status": "unknown"]
            if let usage { payload["usage"] = usage }
            return emit("stream_end", payload, id: id)
        }

        guard !output.isEmpty else {
            var payload: [String: Any] = ["status": "completed"]
            if let explicitOutput = body["output"] as? String, explicitOutput.isEmpty {
                payload["empty_output"] = true
            }
            if let usage { payload["usage"] = usage }
            return emit("stream_end", payload, id: id)
        }

        var payload: [String: Any] = ["status": "completed", "output": output]
        if let usage { payload["usage"] = usage }
        return emit("stream_end", payload, id: id)
    }
}

// MARK: - 会话身份回填

extension GatewayEventMap {

    static func retarget(_ frame: SSEFrame, sessionID: String?) -> SSEFrame {
        guard frame.event == "done" else { return frame }
        guard let sessionID, !sessionID.isEmpty,
              var root = (try? JSONSerialization.jsonObject(with: Data(frame.data.utf8)))
                as? [String: Any] else {
            return SSEFrame(event: "stream_end", data: #"{"status":"completed"}"#, id: frame.id)
        }
        var session = (root["session"] as? [String: Any]) ?? [:]
        session["session_id"] = sessionID
        root["session"] = session
        guard let data = try? JSONSerialization.data(withJSONObject: root),
              let text = String(data: data, encoding: .utf8) else {
            return SSEFrame(event: "stream_end", data: #"{"status":"completed"}"#, id: frame.id)
        }
        return SSEFrame(event: "done", data: text, id: frame.id)
    }
}

// MARK: - 测试辅助

extension GatewayEventMap {

    static func payload(of frame: SSEFrame) -> [String: Any] {
        object(from: frame.data) ?? [:]
    }
}

// MARK: - 解析与编码

private extension GatewayEventMap {

    static func fastTextFrames(_ frame: SSEFrame) -> [SSEFrame]? {
        guard let fields = FastJSONObject.scalarObject(frame.data) else { return nil }
        return fastTextFrames(frame, fields: fields)
    }

    static func fastTextFrames(_ frame: SSEFrame,
                               fields: [String: FastJSONObject.Value],
                               wirePayload: Bool = true) -> [SSEFrame]? {
        let name = eventName(json: fields.string("event"),
            sse: frame.event.lowercased() == "message" ? nil : frame.event)
        guard !name.isEmpty, name != "message" else { return nil }
        switch name {
        case "message.delta":
            guard let delta = fields.string("delta") else { return [] }
            return emitText("token", delta, id: frame.id, wirePayload: wirePayload)
        case "message.interim":
            if case .boolean(true)? = fields["already_streamed"] { return [] }
            guard let interim = fields.string("text") ?? fields.string("interim") else { return [] }
            return emitText("token", interim, id: frame.id, wirePayload: wirePayload)
        case "reasoning.available":
            guard let reasoning = fields.string("text") else { return [] }
            return emitText("reasoning", reasoning, id: frame.id, wirePayload: wirePayload)
        default:
            return nil
        }
    }

    static func eventName(json: String?, sse: String?) -> String {
        let json = json?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let sse = sse?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch (json.flatMap { $0.isEmpty ? nil : $0 }, sse.flatMap { $0.isEmpty ? nil : $0 }) {
        case let (json?, sse?): return json == sse ? json : ""
        case let (json?, nil): return json
        case let (nil, sse?): return sse
        case (nil, nil): return ""
        }
    }

    static func emitText(_ event: String, _ text: String, id: String?,
                         wirePayload: Bool = true) -> [SSEFrame] {
        [SSEFrame(event: event, data: wirePayload ? FastJSONObject.textEnvelope(text) : "",
                  id: id, mappedText: text)]
    }

    static func emit(_ event: String, _ payload: [String: Any], id: String?) -> [SSEFrame] {
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let encoded = String(data: data, encoding: .utf8) else { return [] }
        return [SSEFrame(event: event, data: encoded, id: id)]
    }

    static func object(from data: String) -> [String: Any]? {
        guard let raw = data.data(using: .utf8) else { return nil }
        return GatewayJSON.object(raw)
    }

    static func text(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
              let string = String(data: data, encoding: .utf8) else { return nil }
        return string
    }

    static func boolean(_ value: Any?) -> Bool? {
        guard let value, !(value is NSNull) else { return nil }
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        guard let string = value as? String else { return nil }
        switch string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "yes", "1": return true
        case "false", "no", "0", "": return false
        default: return nil
        }
    }

    static func toolName(_ body: [String: Any]) -> String? {
        for key in ["tool", "name"] {
            if let name = text(body[key]), !name.isEmpty { return name }
        }
        return nil
    }

    static func toolCallID(_ body: [String: Any]) -> String? {
        for key in ["tool_call_id", "tid", "call_id"] {
            if let tid = text(body[key]), !tid.isEmpty { return tid }
        }
        return nil
    }

    static func controlIdentity(_ body: [String: Any], requestKeys: [String]) -> [String: Any] {
        var identity: [String: Any] = [:]
        if let requestID = requestKeys.lazy.compactMap({ text(body[$0]) })
            .first(where: { !$0.isEmpty }) {
            identity["request_id"] = requestID
        }
        if let generation = body["execution_generation"] as? Int {
            identity["execution_generation"] = generation
        }
        return identity
    }
}
