import Foundation

struct SessionSummary: Identifiable, Decodable, Hashable, Sendable {
    let sessionId: String
    var title: String?
    var updatedAt: Double?
    let createdAt: Double?
    let messageCount: Int?
    let profile: String?
    let source: String?
    var archived: Bool?
    var pinned: Bool?
    let preview: String?
    var isStreaming: Bool?
    var model: String?
    let workspace: String?

    var id: String { sessionId }

    func withTitle(_ value: String) -> SessionSummary {
        var copy = self; copy.title = value; return copy
    }
    func withPinned(_ value: Bool) -> SessionSummary {
        var copy = self; copy.pinned = value; return copy
    }
    func withModel(_ value: String) -> SessionSummary {
        var copy = self; copy.model = value; return copy
    }

    var displayTitle: String {
        let t = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "未命名会话" : t
    }

    var updatedDate: Date? {
        guard let updatedAt else { return nil }
        return Date(timeIntervalSince1970: updatedAt > 1_000_000_000_00 ? updatedAt / 1000 : updatedAt)
    }

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case title
        case updatedAt = "updated_at"
        case createdAt = "created_at"
        case messageCount = "message_count"
        case profile
        case source
        case archived
        case pinned
        case preview
        case isStreaming = "is_streaming"
        case model
        case workspace
    }
}

struct SessionListEnvelope: Decodable {
    let sessions: [SessionSummary]

    init(from decoder: Decoder) throws {
        if let arr = try? [SessionSummary](from: decoder) {
            sessions = arr
            return
        }
        let c = try decoder.container(keyedBy: Key.self)
        for k in [Key.sessions, .data, .items] {
            if let arr = try? c.decode([SessionSummary].self, forKey: k) {
                sessions = arr
                return
            }
        }
        throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
            debugDescription: "会话列表缺少有效的数组或 sessions/data/items 字段"))
    }

    enum Key: String, CodingKey { case sessions, data, items }
}

struct AuthStatus: Decodable {
    let authEnabled: Bool?
    let loggedIn: Bool?
    let passwordAuthEnabled: Bool?

    enum CodingKeys: String, CodingKey {
        case authEnabled = "auth_enabled"
        case loggedIn = "logged_in"
        case passwordAuthEnabled = "password_auth_enabled"
    }
}

enum BackendKind: String, Codable, CaseIterable, Identifiable {
    case webui
    case gateway

    var id: String { rawValue }

    var label: String {
        switch self {
        case .webui: return "旧版连接"
        case .gateway: return "网关直连"
        }
    }

    var hint: String {
        switch self {
        case .webui: return "旧连接已停用；原配置和本地数据保留"
        case .gateway: return "直连 Hermes 网关，分支会带上完整历史"
        }
    }
}

struct HermesInstance: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var baseURL: String
    var backend: BackendKind = .gateway
    var apiKey: String = ""
    var webuiBaseURL: String = ""
    var gatewayDataPath: String = ""

    static let invalidPlaceholderBaseURL = "https://invalid.invalid"

    init(id: UUID = UUID(), name: String, baseURL: String,
         backend: BackendKind = .gateway, apiKey: String = "", webuiBaseURL: String = "",
         gatewayDataPath: String = "") {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.backend = backend
        self.apiKey = apiKey
        self.webuiBaseURL = webuiBaseURL
        self.gatewayDataPath = gatewayDataPath
    }

    enum CodingKeys: String, CodingKey {
        case id, name, baseURL, backend, apiKey, webuiBaseURL, gatewayDataPath
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        baseURL = try c.decode(String.self, forKey: .baseURL)
        backend = try c.decodeIfPresent(BackendKind.self, forKey: .backend) ?? .webui
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
        webuiBaseURL = try c.decodeIfPresent(String.self, forKey: .webuiBaseURL) ?? ""
        gatewayDataPath = try c.decodeIfPresent(String.self, forKey: .gatewayDataPath) ?? ""
    }
}

extension SessionSummary {
    static func placeholder(id: String) -> SessionSummary {
        SessionSummary(sessionId: id, title: "新会话", updatedAt: Date().timeIntervalSince1970,
                       createdAt: nil, messageCount: nil, profile: nil, source: nil,
                       archived: false, pinned: false, preview: nil, isStreaming: nil,
                       model: nil, workspace: nil)
    }
}

struct ModelOption: Identifiable, Equatable {
    let model: String
    let providerID: String?
    let label: String
    let providerLabel: String
    var id: String { (providerID ?? "") + "/" + model }
}

enum BranchResponse {
    static func sessionID(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        for candidate in [(root["session"] as? [String: Any])?["session_id"], root["session_id"]] {
            if let value = candidate as? String,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }
        return nil
    }
}

enum ModelCatalogError: Error, LocalizedError {
    case malformed
    case server(String)
    var errorDescription: String? {
        switch self {
        case .malformed: return "模型目录格式无法识别"
        case .server(let text): return text
        }
    }
}

struct ModelCatalog: Equatable {
    let activeProvider: String?
    let defaultModel: String?
    let options: [ModelOption]

    init(data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ModelCatalogError.malformed
        }
        if let error = root["error"], !(error is NSNull), !(error as? String == "") {
            throw ModelCatalogError.server(error as? String ?? "模型目录读取失败")
        }
        activeProvider = root["active_provider"] as? String
        defaultModel = root["default_model"] as? String
        var list: [ModelOption] = []
        var seen = Set<String>()
        guard let groups = root["groups"] as? [[String: Any]] else { throw ModelCatalogError.malformed }
        for group in groups {
            let providerID = group["provider_id"] as? String
            let providerLabel = (group["provider"] as? String) ?? (providerID ?? "")
            for entry in (group["models"] as? [[String: Any]] ?? []) {
                guard let raw = entry["id"] as? String else { continue }
                let model = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !model.isEmpty else { continue }
                let label = (entry["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? model
                let option = ModelOption(model: model, providerID: providerID,
                                         label: label, providerLabel: providerLabel)
                guard seen.insert(option.id).inserted else { continue }
                list.append(option)
            }
        }
        options = list
    }

    func option(matching model: String?, provider: String?) -> ModelOption? {
        guard let model, !model.isEmpty else { return nil }
        if let provider, !provider.isEmpty {
            return options.first { $0.model == model && ($0.providerID ?? "") == provider }
        }
        let candidates = options.filter { $0.model == model }
        return candidates.count == 1 ? candidates[0] : nil
    }
}
