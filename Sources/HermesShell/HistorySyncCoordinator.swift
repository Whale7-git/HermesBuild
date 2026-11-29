import Foundation

/// Read-only contiguous coverage, independent of execution and admission.
/// The caller owns publication, cancellation and the lifetime of progress.
@MainActor
enum HistorySyncCoordinator {
    typealias Loader = @MainActor (String, Int?) async throws -> ChatSnapshot

    struct Progress {
        fileprivate var pages: [ChatSnapshot] = []
        fileprivate var bytes = 0
    }

    private static func sameHead(_ lhs: ChatSnapshot, _ rhs: ChatSnapshot) -> Bool {
        lhs.sessionID == rhs.sessionID && !lhs.readOnly && !rhs.readOnly &&
            lhs.olderOffset == rhs.olderOffset && lhs.rawMessageEndIndex == rhs.rawMessageEndIndex &&
            lhs.messages == rhs.messages && lhs.tools == rhs.tools
    }

    private static func cost(_ page: ChatSnapshot) -> Int {
        page.messages.reduce(0) { $0 + $1.content.utf8.count + 256 } +
            page.tools.reduce(0) { $0 + $1.args.utf8.count + $1.result.utf8.count + 256 }
    }

    /// Compatibility for one-shot coverage tests.
    static func cover(head: ChatSnapshot, earliest: Int?, maxPages: Int = 8,
                      load: Loader) async throws -> ChatSnapshot {
        var progress = Progress()
        return try await cover(head: head, earliest: earliest, progress: &progress,
                               maxPages: maxPages, load: load)
    }

    /// Retain already verified adjacent pages across transient read failures,
    /// but invalidate them when the head changes. Each invocation has its own
    /// request budget and a bounded content-only memory budget. An incomplete
    /// result is never a proof for a turn outside its coverage.
    static func cover(head: ChatSnapshot, earliest: Int?, progress: inout Progress,
                      maxPages: Int = 8, load: Loader) async throws -> ChatSnapshot {
        try Task.checkCancellation()
        guard !head.readOnly, let earliest, earliest >= 0,
              earliest < head.olderOffset, maxPages > 1 else {
            progress = Progress()
            return head
        }
        if let saved = progress.pages.first, !sameHead(saved, head) {
            progress = Progress()
        }
        if progress.pages.isEmpty {
            progress.pages = [head]
            progress.bytes = cost(head)
        }
        // Incremental lookback avoids scanning the same newest eight pages
        // forever. Oversized histories remain protected, never silently lost.
        var remaining = maxPages - 1
        while let oldest = progress.pages.last, oldest.olderOffset > earliest,
              remaining > 0, progress.pages.count < 128,
              progress.bytes < 32 * 1024 * 1024 {
            let page = try await load(head.sessionID, oldest.olderOffset)
            try Task.checkCancellation()
            guard page.sessionID == head.sessionID, !page.readOnly,
                  page.rawMessageEndIndex == oldest.olderOffset,
                  page.olderOffset < oldest.olderOffset else {
                progress = Progress()
                throw ChatCoreError.malformed("noncontiguous history")
            }
            let pageBytes = cost(page)
            guard pageBytes <= 32 * 1024 * 1024 - progress.bytes else { break }
            progress.pages.append(page)
            progress.bytes += pageBytes
            remaining -= 1
        }
        // A GET may have raced compaction or another client's append.
        // On failure, keep data for a later revalidation, not publication.
        let current = try await load(head.sessionID, nil)
        try Task.checkCancellation()
        guard sameHead(current, head) else {
            progress = Progress()
            throw ChatCoreError.malformed("history changed during coverage")
        }
        return try ChatSnapshot(contentPagesNewestFirst: progress.pages)
    }
}
