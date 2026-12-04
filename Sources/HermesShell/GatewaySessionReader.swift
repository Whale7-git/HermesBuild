import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum GatewaySessionPaging {
    static let pageSize = 200

    static let maxRequests = 120

    static let maxSessions = 20_000

    static let pageTimeout: TimeInterval = 20

    static let maxFullyFilteredPages = 5
}

enum GatewaySessionReader {
    struct DecodedPage: Sendable {
        let rows: [SessionSummary]
        let rawCount: Int
        let hasMore: Bool
    }

    static func decodePage(_ data: Data, size: Int) throws -> DecodedPage {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = root["data"] as? [Any] else { throw APIError.badResponse }
        return DecodedPage(
            rows: try GatewayDecode.sessions(root: root),
            rawCount: raw.count,
            hasMore: root["has_more"] as? Bool ?? (raw.count >= size))
    }

    @MainActor
    static func all(requests: GatewayRequests, load: (URLRequest) async throws -> Data) async throws -> [SessionSummary] {
        var result: [SessionSummary] = []
        var seen = Set<String>()
        let size = GatewaySessionPaging.pageSize
        var filteredPages = 0
        var requestsSpent = 0
        var page = 0

        while true {
            try Task.checkCancellation()

            guard requestsSpent < GatewaySessionPaging.maxRequests else {
                throw APIError.http(
                    429,
                    "会话列表加载超时，请稍后重试")
            }
            requestsSpent += 1

            var request = try requests.sessions(limit: size, offset: page * size)
            request.timeoutInterval = GatewaySessionPaging.pageTimeout
            page += 1
            let data = try await load(request)

            let decoded = try await Task.detached(priority: .userInitiated) {
                try GatewaySessionReader.decodePage(data, size: size)
            }.value
            try Task.checkCancellation()
            let rows = decoded.rows
            let new = rows.filter { seen.insert($0.sessionId).inserted }
            result.append(contentsOf: new)
            let hasMore = decoded.hasMore
            if !hasMore { return result }
            guard result.count < GatewaySessionPaging.maxSessions else {
                throw APIError.http(
                    413,
                    "会话超过本次加载上限（\(GatewaySessionPaging.maxSessions) 条），未返回不完整结果")
            }

            if rows.isEmpty {
                guard decoded.rawCount > 0 else {
                    throw GatewayDecodeError.malformed("会话列表加载未完成，请刷新重试")
                }
                filteredPages += 1
                guard filteredPages < GatewaySessionPaging.maxFullyFilteredPages else {
                    throw GatewayDecodeError.malformed(
                        "会话列表未读取完整，请稍后重试")
                }
                continue
            }
            filteredPages = 0

            guard !new.isEmpty else {
                throw GatewayDecodeError.malformed("会话列表加载未完成，请刷新重试")
            }
        }
    }
}
