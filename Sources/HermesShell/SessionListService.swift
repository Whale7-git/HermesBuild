import Foundation

@MainActor protocol SessionDiscoveryService {
    func searchSessions(query: String) async throws -> SessionSearchResponse
    func archivedSessions(offset: Int, limit: Int) async throws -> ArchivedSessionPage
}
