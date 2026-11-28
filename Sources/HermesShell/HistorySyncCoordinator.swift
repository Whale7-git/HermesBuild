import Foundation

/// Single read-only coverage algorithm for the live model. It owns no second
/// transcript, cursor state machine or admission flag. Each result is a
/// bounded temporary value; the caller owns publication and cancellation.
@MainActor
enum HistorySyncCoordinator {
    typealias Loader = @MainActor (String, Int?) async throws -> ChatSnapshot

    /// Cover the oldest unsynchronized exact boundary, if reachable within
    /// the current budget. Re-read the head to reject concurrent rewrites.
    /// A partial result may be displayed, never used to claim complete proof.
    static func cover(head: ChatSnapshot, earliest: Int?, maxPages: Int = 8,
                      load: Loader) async throws -> ChatSnapshot {
        try Task.checkCancellation()
        guard !head.readOnly, let earliest, earliest >= 0,
              earliest < head.olderOffset, maxPages > 1 else { return head }
        var pages = [head]
        while let oldest = pages.last, oldest.olderOffset > earliest,
              pages.count < maxPages {
            let page = try await load(head.sessionID, oldest.olderOffset)
            try Task.checkCancellation()
            guard page.sessionID == head.sessionID, !page.readOnly,
                  page.rawMessageEndIndex == oldest.olderOffset,
                  page.olderOffset < oldest.olderOffset else {
                throw ChatCoreError.malformed("noncontiguous history")
            }
            pages.append(page)
        }
        // A GET may have raced compaction or another client's append.
        let current = try await load(head.sessionID, nil)
        try Task.checkCancellation()
        guard current.sessionID == head.sessionID, !current.readOnly,
              current.olderOffset == head.olderOffset,
              current.rawMessageEndIndex == head.rawMessageEndIndex,
              current.messages == head.messages, current.tools == head.tools else {
            throw ChatCoreError.malformed("history changed during coverage")
        }
        return try ChatSnapshot(contentPagesNewestFirst: pages)
    }
}
