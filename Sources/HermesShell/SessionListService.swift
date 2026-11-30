import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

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
