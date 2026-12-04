import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum GatewayRequestError: LocalizedError {
    case invalidBaseURL, invalidID, invalidReasoningEffort, invalidApprovalRequest, invalidSubmissionKey

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL: "网关地址无效：仅支持 http/https，且不能带用户信息、查询或片段"
        case .invalidID: "会话或任务编号无效"
        case .invalidReasoningEffort: "无效的推理强度，消息未提交"
        case .invalidApprovalRequest: "审批缺少服务端请求标识或执行代次，未发送"
        case .invalidSubmissionKey: "发送标识无效，消息未提交"
        }
    }
}

struct GatewayRequests {
    let baseURL: URL
    let apiKey: String

    func sessions(limit: Int = 100, offset: Int = 0) throws -> URLRequest {
        try make("api/sessions", query: [
            URLQueryItem(name: "limit", value: String(max(1, limit))),
            URLQueryItem(name: "offset", value: String(max(0, offset))),
        ])
    }

    func messages(sessionID: String, limit: Int, offset: Int, order: String = "latest") throws -> URLRequest {
        try sessionRequest(sessionID, "/messages", query: [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "order", value: order),
        ])
    }

    func session(sessionID: String) throws -> URLRequest {
        try sessionRequest(sessionID)
    }

    func createSession(title: String?, model: String?) throws -> URLRequest {
        try make("api/sessions", body: compact(["title": title, "model": model]))
    }

    func patchSession(sessionID: String, title: String?, pinned: Bool?, archived: Bool?) throws -> URLRequest {
        try sessionRequest(sessionID,
            body: compact(["title": title, "pinned": pinned, "archived": archived]),
            method: "PATCH")
    }

    func deleteSession(sessionID: String) throws -> URLRequest {
        try sessionRequest(sessionID, method: "DELETE")
    }

    func fork(sessionID: String, keepCount: Int?) throws -> URLRequest {
        try sessionRequest(sessionID, "/fork", body: [:])
    }

    func setModel(sessionID: String, model: String, provider: String?) throws -> URLRequest {
        try sessionRequest(sessionID, "/model", body: compact(["model": model, "provider": provider]))
    }

    func startRun(sessionID: String, text: String) throws -> URLRequest {
        try startRun(sessionID: sessionID, text: text, model: nil, provider: nil)
    }

    func startRun(sessionID: String, text: String, model: String?, provider: String?,
                  reasoningEffort: String? = nil, submissionKey: String? = nil) throws -> URLRequest {
        let id = try Self.validatedID(sessionID)
        var body: [String: Any] = ["input": text, "session_id": id]
        if let model, !model.isEmpty { body["model"] = model }
        if let provider, !provider.isEmpty { body["provider"] = provider }
        if let reasoningEffort {
            guard ReasoningEffortPolicy.allowed(reasoningEffort) else {
                throw GatewayRequestError.invalidReasoningEffort
            }
            body["model_options"] = ["reasoning_effort": reasoningEffort]
        }
        var request = try make("v1/runs", body: body)
        if let submissionKey {
            guard !submissionKey.isEmpty, submissionKey.utf8.count <= 255,
                  submissionKey.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw GatewayRequestError.invalidSubmissionKey
            }
            request.setValue(submissionKey, forHTTPHeaderField: "Idempotency-Key")
        }
        return request
    }

    func runEvents(runID: String, lastEventID: String?) throws -> URLRequest {
        let resume = lastEventID.flatMap { $0.isEmpty ? nil : $0 }
        var request = try runRequest(runID, "/events",
            query: resume.map { [URLQueryItem(name: "last_seq", value: $0)] } ?? [],
            timeout: 600)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let resume { request.setValue(resume, forHTTPHeaderField: "Last-Event-ID") }
        return request
    }

    func stopRun(runID: String) throws -> URLRequest {
        try runRequest(runID, "/stop", body: [:])
    }

    func runStatus(runID: String) throws -> URLRequest {
        try runRequest(runID)
    }

    func advertisedCapabilities() throws -> URLRequest {
        try make("v1/capabilities")
    }

    func resolveUnknownRun(runID: String, admissionID: String, executionGeneration: Int) throws -> URLRequest {
        guard !admissionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              executionGeneration >= 0 else { throw GatewayRequestError.invalidID }
        return try runRequest(runID, "/resolve-unknown", body: [
            "admission_id": admissionID,
            "execution_generation": executionGeneration,
        ])
    }

    func steerRun(runID: String, text: String) throws -> URLRequest {
        try runRequest(runID, "/steer", body: ["input": text])
    }

    func modelOptions() throws -> URLRequest {
        try make("api/model/options")
    }

    func approveRun(runID: String, choice: String, requestID: String,
                    executionGeneration: Int) throws -> URLRequest {
        guard !requestID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              executionGeneration >= 0 else { throw GatewayRequestError.invalidApprovalRequest }
        return try controlRequest(runID, "approval", [
            "choice": choice, "request_id": requestID,
            "execution_generation": executionGeneration,
        ])
    }

    func clarifyRun(runID: String, answer: String, requestID: String,
                    executionGeneration: Int) throws -> URLRequest {
        try controlRequest(runID, "clarify", [
            "request_id": requestID,
            "execution_generation": executionGeneration,
            "answer": answer,
        ])
    }

    private func sessionRequest(_ id: String, _ suffix: String = "", query: [URLQueryItem] = [],
                                body: [String: Any]? = nil, method: String? = nil) throws -> URLRequest {
        let id = try Self.validatedID(id)
        return try make("api/sessions/\(id)\(suffix)", query: query, body: body, method: method)
    }

    private func runRequest(_ id: String, _ suffix: String = "", query: [URLQueryItem] = [],
                            body: [String: Any]? = nil, timeout: TimeInterval = 30) throws -> URLRequest {
        let id = try Self.validatedID(id)
        return try make("v1/runs/\(id)\(suffix)", query: query, body: body, timeout: timeout)
    }

    private func controlRequest(_ id: String, _ kind: String, _ body: [String: Any]) throws -> URLRequest {
        try runRequest(id, "/\(kind)", body: body)
    }

    private func compact(_ fields: [String: Any?]) -> [String: Any] {
        fields.compactMapValues { $0 }
    }

    private func make(_ path: String, query: [URLQueryItem] = [], body: [String: Any]? = nil,
                      method: String? = nil, timeout: TimeInterval = 30) throws -> URLRequest {
        var url = try Self.validatedBase(baseURL)
        for segment in path.split(separator: "/") { url.appendPathComponent(String(segment)) }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw GatewayRequestError.invalidBaseURL
        }
        if !query.isEmpty {
            parts.queryItems = query
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let finalURL = parts.url else { throw GatewayRequestError.invalidBaseURL }
        var request = URLRequest(url: finalURL, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: timeout)
        request.httpMethod = method ?? (body == nil ? "GET" : "POST")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private static let forbiddenIDScalars = CharacterSet(charactersIn: "/?#\\\r\n\0")

    private static func validatedID(_ value: String) throws -> String {
        guard !value.isEmpty,
              !value.unicodeScalars.contains(where: { forbiddenIDScalars.contains($0) }) else {
            throw GatewayRequestError.invalidID
        }
        return value
    }

    private static func validatedBase(_ url: URL) throws -> URL {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else {
            throw GatewayRequestError.invalidBaseURL
        }
        return url
    }
}

enum GatewayPaging {
    static func nextOffset(loadedCount: Int) -> Int { Swift.max(0, loadedCount) }
    static func pageSize(`default`: Int = 60, max: Int = 200) -> Int {
        Swift.min(Swift.max(1, `default`), Swift.max(1, max))
    }
}
