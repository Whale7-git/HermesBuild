import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 具备搜索/归档能力的后端。单独一个协议，避免把 SessionDiscoveryService
/// 拖进只需要「聊天 + 会话列表」的实现（也让 AppState 的离线测试不必引入它）。
@MainActor protocol DiscoveryProviding: AnyObject {
    /// 不支持搜索或归档时为 nil。
    var discovery: SessionDiscoveryService? { get }
}

@MainActor protocol SessionDiscoveryService {
    func searchSessions(query: String) async throws -> SessionSearchResponse
    func archivedSessions(offset: Int, limit: Int) async throws -> ArchivedSessionPage
}

/// 能力缺失时的占位实现：明确抛错，绝不静默返回空列表冒充「没有搜索结果」。
@MainActor
struct UnavailableDiscoveryService: SessionDiscoveryService {
    func searchSessions(query: String) async throws -> SessionSearchResponse {
        throw SessionDiscoveryError.unsupported
    }
    func archivedSessions(offset: Int, limit: Int) async throws -> ArchivedSessionPage {
        throw SessionDiscoveryError.unsupported
    }
}
