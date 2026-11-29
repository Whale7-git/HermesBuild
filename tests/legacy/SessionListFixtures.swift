import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@MainActor struct SessionListService: SessionDiscoveryService {
    let requests: ChatRequests
    let perform: (URLRequest) async throws -> Data

    func searchSessions(query: String) async throws -> SessionSearchResponse {
        try SessionSearchResponse(data: await perform(requests.searchSessions(query: query)))
    }

    func archivedSessions(offset: Int, limit: Int) async throws -> ArchivedSessionPage {
        try ArchivedSessionPage(data: await perform(requests.archivedSessions(offset: offset, limit: limit)))
    }
}

extension ChatRequests {
    /// depth=0 is explicitly supported by the deployed route: scan the full transcript.
    func searchSessions(query: String) throws -> URLRequest {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { throw SessionDiscoveryError.invalidRequest }
        return try make("api/sessions/search", query: [
            URLQueryItem(name: "q", value: q),
            URLQueryItem(name: "content", value: "1"),
            URLQueryItem(name: "depth", value: "0"),
            URLQueryItem(name: "all_profiles", value: "0")
        ])
    }

    /// Only archived rows have a deployed pagination contract; active rows remain unpaged.
    func archivedSessions(offset: Int, limit: Int) throws -> URLRequest {
        guard (0...200_000).contains(offset), (1...2000).contains(limit) else { throw SessionDiscoveryError.invalidRequest }
        return try make("api/sessions", query: [
            URLQueryItem(name: "include_archived", value: "1"),
            URLQueryItem(name: "archived_offset", value: String(offset)),
            URLQueryItem(name: "archived_limit", value: String(limit)),
            URLQueryItem(name: "all_profiles", value: "0")
        ])
    }
}

