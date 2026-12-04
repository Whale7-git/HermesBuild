import Foundation

enum GatewaySessionFilter {

    private static let snippetPadding = 24

    static func search(_ sessions: [SessionSummary], query: String, limit: Int = 50) -> [SessionSummary] {
        guard limit > 0 else { return [] }
        let terms = searchTerms(query)
        guard !terms.isEmpty else { return [] }

        var titleHits: [SessionSummary] = []
        var previewHits: [SessionSummary] = []
        titleHits.reserveCapacity(min(limit, sessions.count))
        previewHits.reserveCapacity(min(limit, sessions.count))

        for session in sessions {
            let title = (session.title ?? "").lowercased()
            let preview = (session.preview ?? "").lowercased()
            var hitInTitle = false
            var matchedAll = true
            for term in terms {
                if !title.isEmpty, title.contains(term) {
                    hitInTitle = true
                } else if !preview.isEmpty, preview.contains(term) {
                    continue
                } else {
                    matchedAll = false
                    break
                }
            }
            guard matchedAll else { continue }
            if hitInTitle {
                titleHits.append(session)
            } else {
                previewHits.append(session)
            }
        }

        return Array((titleHits + previewHits).prefix(limit))
    }

    static func archived(_ sessions: [SessionSummary]) -> [SessionSummary] {
        sessions
            .filter { $0.archived == true }
            .enumerated()
            .sorted { lhs, rhs in
                let left = lhs.element.updatedDate?.timeIntervalSince1970 ?? -Double.greatestFiniteMagnitude
                let right = rhs.element.updatedDate?.timeIntervalSince1970 ?? -Double.greatestFiniteMagnitude
                if left == right { return lhs.offset < rhs.offset }
                return left > right
            }
            .map(\.element)
    }

    static func active(_ sessions: [SessionSummary]) -> [SessionSummary] {
        sessions.filter { $0.archived != true }
    }

    private static func searchTerms(_ query: String) -> [String] {
        query
            .split(whereSeparator: { $0.isWhitespace })
            .map { $0.lowercased() }
            .filter { !$0.isEmpty }
    }
}

extension GatewaySessionFilter {

    static func snippet(for session: SessionSummary, query: String) -> String? {
        guard let preview = session.preview, !preview.isEmpty else { return nil }
        let terms = searchTerms(query)
        guard !terms.isEmpty else { return nil }

        var first: Range<String.Index>?
        for term in terms {
            guard let found = preview.range(of: term, options: .caseInsensitive,
                                           range: nil, locale: nil) else { continue }
            if let current = first, current.lowerBound <= found.lowerBound { continue }
            first = found
        }
        guard let hit = first else { return nil }

        let start = preview.index(hit.lowerBound, offsetBy: -snippetPadding,
                                  limitedBy: preview.startIndex) ?? preview.startIndex
        let end = preview.index(hit.upperBound, offsetBy: snippetPadding,
                                limitedBy: preview.endIndex) ?? preview.endIndex
        let core = preview[start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        let head = start > preview.startIndex ? "…" : ""
        let tail = end < preview.endIndex ? "…" : ""
        return head + core + tail
    }
}
