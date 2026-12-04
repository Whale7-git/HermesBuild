import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum GatewayRequestError: LocalizedError {
    case invalidBaseURL, invalidID, invalidReasoningEffort, invalidApprovalRequest, invalidSubmissionKey

    var errorDescription: String? {
        switch self {
        case .invalidBaseURL: return "网关地址无效：仅支持 http/https，且不能带用户信息、查询或片段"
        case .invalidID: return "会话或任务编号无效"
        case .invalidReasoningEffort: return "无效的推理强度，消息未提交"
        case .invalidApprovalRequest: return "审批缺少服务端请求标识或执行代次，未发送"
        case .invalidSubmissionKey: return "发送标识无效，消息未提交"
        }
    }
}

struct GatewayRequests {
    let baseURL: URL
    let apiKey: String

    // MARK: - 会话

    func sessions(limit: Int = 100, offset: Int = 0) throws -> URLRequest {
        try make("api/sessions", query: [
            URLQueryItem(name: "limit", value: String(max(1, limit))),
            URLQueryItem(name: "offset", value: String(max(0, offset))),
        ])
    }

    func messages(sessionID: String, limit: Int, offset: Int, order: String = "latest") throws -> URLRequest {
        let id = try Self.validatedID(sessionID)
        return try make("api/sessions/\(id)/messages", query: [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "order", value: order)
        ])
    }

    func session(sessionID: String) throws -> URLRequest {
        let id = try Self.validatedID(sessionID)
        return try make("api/sessions/\(id)")
    }

    func createSession(title: String? = nil, model: String? = nil) throws -> URLRequest {
        var body: [String: Any] = [:]
        if let title { body["title"] = title }
        if let model { body["model"] = model }
        return try make("api/sessions", body: body)
    }

    func patchSession(sessionID: String, title: String?, pinned: Bool?, archived: Bool?) throws -> URLRequest {
        let id = try Self.validatedID(sessionID)
        var body: [String: Any] = [:]
        if let title { body["title"] = title }
        if let pinned { body["pinned"] = pinned }
        if let archived { body["archived"] = archived }
        return try make("api/sessions/\(id)", body: body, method: "PATCH")
    }

    func deleteSession(sessionID: String) throws -> URLRequest {
        let id = try Self.validatedID(sessionID)
        return try make("api/sessions/\(id)", method: "DELETE")
    }

    func fork(sessionID: String, keepCount: Int?) throws -> URLRequest {
        let id = try Self.validatedID(sessionID)
        return try make("api/sessions/\(id)/fork", body: [:])
    }

    func setModel(sessionID: String, model: String, provider: String?) throws -> URLRequest {
        let id = try Self.validatedID(sessionID)
        var body: [String: Any] = ["model": model]
        if let provider { body["provider"] = provider }
        return try make("api/sessions/\(id)/model", body: body)
    }

    // MARK: - 运行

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
        let id = try Self.validatedID(runID)
        let resume = lastEventID.flatMap { $0.isEmpty ? nil : $0 }
        var query: [URLQueryItem] = []
        if let resume { query.append(URLQueryItem(name: "last_seq", value: resume)) }
        var request = try make("v1/runs/\(id)/events", query: query, timeout: 600)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let resume { request.setValue(resume, forHTTPHeaderField: "Last-Event-ID") }
        return request
    }

    func stopRun(runID: String) throws -> URLRequest {
        let id = try Self.validatedID(runID)
        return try make("v1/runs/\(id)/stop", body: [:])
    }

    func runStatus(runID: String) throws -> URLRequest {
        let id = try Self.validatedID(runID)
        return try make("v1/runs/\(id)")
    }

    func advertisedCapabilities() throws -> URLRequest {
        try make("v1/capabilities")
    }

    func resolveUnknownRun(runID: String, admissionID: String, executionGeneration: Int) throws -> URLRequest {
        let id = try Self.validatedID(runID)
        guard !admissionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              executionGeneration >= 0 else { throw GatewayRequestError.invalidID }
        return try make("v1/runs/\(id)/resolve-unknown", body: [
            "admission_id": admissionID,
            "execution_generation": executionGeneration
        ])
    }

    func steerRun(runID: String, text: String) throws -> URLRequest {
        let id = try Self.validatedID(runID)
        return try make("v1/runs/\(id)/steer", body: ["input": text])
    }

    func modelOptions() throws -> URLRequest {
        try make("api/model/options")
    }

    func approveRun(runID: String, choice: String, requestID: String,
                    executionGeneration: Int) throws -> URLRequest {
        let id = try Self.validatedID(runID)
        guard !requestID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              executionGeneration >= 0 else { throw GatewayRequestError.invalidApprovalRequest }
        let body: [String: Any] = [
            "choice": choice, "request_id": requestID,
            "execution_generation": executionGeneration
        ]
        return try make("v1/runs/\(id)/approval", body: body)
    }

    func clarifyRun(runID: String, answer: String, requestID: String,
                    executionGeneration: Int) throws -> URLRequest {
        let id = try Self.validatedID(runID)
        let body: [String: Any] = [
            "request_id": requestID,
            "execution_generation": executionGeneration,
            "answer": answer,
        ]
        return try make("v1/runs/\(id)/clarify", body: body)
    }

    // MARK: - 构造

    private func make(_ path: String, query: [URLQueryItem] = [], body: [String: Any]? = nil,
                      method: String? = nil, timeout: TimeInterval = 30) throws -> URLRequest {
        var url = try Self.validatedBase(baseURL)
        for segment in path.split(separator: "/") {
            url.appendPathComponent(String(segment))
        }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw GatewayRequestError.invalidBaseURL
        }
        if !query.isEmpty {
            parts.queryItems = query
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let finalURL = parts.url else { throw GatewayRequestError.invalidBaseURL }
        var request = URLRequest(url: finalURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method ?? (body == nil ? "GET" : "POST")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    // MARK: - 校验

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
    static func nextOffset(loadedCount: Int) -> Int {
        Swift.max(0, loadedCount)
    }

    static func pageSize(`default`: Int = 60, max: Int = 200) -> Int {
        Swift.min(Swift.max(1, `default`), Swift.max(1, max))
    }
}
