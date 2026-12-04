import Foundation

struct ConversationStore {
    var accumulator = ChatTranscript()
    var archives: [RunReplyArchive] = []
    var confirmedHistory: ChatHistoryRecord?
    var confirmedEnd: Int?
    var hasAttemptedCacheRead = false
    var historyFresh = false
    var executionAuthorityVerified = false
    var readActivity: ConversationReadActivity = .idle

    private var archiveRevision: UInt64 = 0
    private var cachedPresentation: ChatTranscript?
    private var cachedSourceStructureID: UUID?
    private var cachedSourceStructureRevision: UInt64 = 0
    private var cachedArchiveRevision: UInt64 = 0

    mutating func projectedPresentation() -> ChatTranscript {
        guard !archives.isEmpty else {
            cachedPresentation = nil
            cachedSourceStructureID = nil
            return accumulator
        }
        if var cached = cachedPresentation,
           cachedSourceStructureID == accumulator.transcriptStructureID,
           cachedSourceStructureRevision == accumulator.transcriptStructureRevision,
           cachedArchiveRevision == archiveRevision,
           cached.adoptTailOnly(from: accumulator) {
            cachedPresentation = cached
            return cached
        }
        let projected = RunReplyArchive.project(accumulator, archives: archives)
        cachedPresentation = projected
        cachedSourceStructureID = accumulator.transcriptStructureID
        cachedSourceStructureRevision = accumulator.transcriptStructureRevision
        cachedArchiveRevision = archiveRevision
        return projected
    }

    mutating func restoreArchives(from store: ChatDraftStore,
                                  scope: String, sessionID: String) -> LocalStoreWriteResult {
        let loaded = store.loadRunArchives()
        var invalid = !loaded.result.succeeded
        archives = loaded.value.compactMap { stored in
            guard let record = try? JSONDecoder().decode(RunReplyArchive.self, from: stored.payload),
                  record.valid(scope: scope, sessionID: sessionID, runID: stored.runID) else {
                invalid = true
                return nil
            }
            return record
        }.sorted { ($0.createdAt, $0.runID) < ($1.createdAt, $1.runID) }
        archiveRevision &+= 1
        return invalid ? .failed(loaded.result.failure ?? .corruptFile) : .ok
    }

    mutating func persistTerminalReply(for receipt: ActiveTurnRecovery, scope: String,
                                       sessionID: String, output: String?,
                                       userConfirmedEnded: Bool,
                                       to store: ChatDraftStore) -> LocalStoreWriteResult {
        if let existing = archives.first(where: { $0.runID == receipt.runID }) {
            let exact = existing.receipt == receipt && existing.historySettlement == nil &&
                existing.valid(scope: scope, sessionID: sessionID, runID: receipt.runID)
            return exact ? .ok : .failed(.corruptFile)
        }
        var projections: [ChatTranscript] = []
        let saved = store.loadCheckpoint()
        if saved.result.succeeded, let bytes = saved.value,
           let checkpoint = try? JSONDecoder().decode(RunRecoveryCheckpoint.self, from: bytes),
           checkpoint.version == 1, checkpoint.scope == scope,
           checkpoint.sessionID == sessionID {
            var preTerminal = receipt
            preTerminal.terminalStatus = checkpoint.receipt.terminalStatus
            preTerminal.terminalAllowsEmptyReply = checkpoint.receipt.terminalAllowsEmptyReply
            if checkpoint.receipt == preTerminal { projections.append(checkpoint.projection) }
        }
        projections.append(accumulator)
        let record = RunReplyArchive.capture(scope: scope, sessionID: sessionID,
            receipt: receipt, outcome: receipt.terminalStatus, projections: projections,
            output: output, userConfirmedEnded: userConfirmedEnded)
        return persistArchive(record, to: store)
    }

    mutating func persistHistorySettledReply(for receipt: ActiveTurnRecovery,
                                             pages: [ChatSnapshot], proof: HistoryContentSettlement,
                                             scope: String, sessionID: String,
                                             to store: ChatDraftStore) -> LocalStoreWriteResult {
        if let existing = archives.first(where: { $0.runID == receipt.runID }) {
            let exact = existing.receipt == receipt && existing.historySettlement == proof &&
                existing.valid(scope: scope, sessionID: sessionID, runID: receipt.runID)
            return exact ? .ok : .failed(.corruptFile)
        }
        let record = RunReplyArchive.captureHistorySettlement(scope: scope, sessionID: sessionID,
            receipt: receipt, pages: pages, proof: proof)
        return persistArchive(record, to: store)
    }

    mutating func persistObservedTerminalReply(runID: String, outcome: RunTerminalStatus,
                                               scope: String, sessionID: String,
                                               output: String?,
                                               to store: ChatDraftStore) -> LocalStoreWriteResult {
        if let existing = archives.first(where: { $0.runID == runID }) {
            let exact = existing.receipt == nil && existing.outcome == outcome &&
                existing.valid(scope: scope, sessionID: sessionID, runID: runID)
            return exact ? .ok : .failed(.corruptFile)
        }
        let record = RunReplyArchive.captureObserved(scope: scope, sessionID: sessionID,
            runID: runID, outcome: outcome, projection: accumulator, output: output)
        return persistArchive(record, to: store)
    }

    mutating func settleTerminal(
        receipt: ActiveTurnRecovery?,
        runID: String,
        outcome: RunTerminalStatus?,
        output: String?,
        scope: String,
        sessionID: String,
        userConfirmedEnded: Bool,
        historySettlement: (pages: [ChatSnapshot], proof: HistoryContentSettlement)?,
        to store: ChatDraftStore
    ) -> LocalStoreWriteResult {
        if let receipt, let historySettlement {
            return persistHistorySettledReply(
                for: receipt, pages: historySettlement.pages,
                proof: historySettlement.proof, scope: scope,
                sessionID: sessionID, to: store)
        }
        if let receipt {
            return persistTerminalReply(
                for: receipt, scope: scope, sessionID: sessionID,
                output: output, userConfirmedEnded: userConfirmedEnded, to: store)
        }
        guard let outcome else { return .failed(.corruptFile) }
        return persistObservedTerminalReply(
            runID: runID, outcome: outcome, scope: scope,
            sessionID: sessionID, output: output, to: store)
    }

    func archivesAreReadable(from store: ChatDraftStore, scope: String, sessionID: String) -> Bool {
        let verified = store.loadRunArchives()
        return verified.result.succeeded && verified.value.allSatisfy { saved in
            (try? JSONDecoder().decode(RunReplyArchive.self, from: saved.payload))?
                .valid(scope: scope, sessionID: sessionID, runID: saved.runID) == true
        }
    }

    mutating func detachArchivedProjection(runID: String) {
        guard let archived = archives.first(where: { $0.runID == runID }) else { return }
        let archivedMessages = Set(archived.messages.map(\.id))
        let archivedTools = Set(archived.tools.map(\.id))
        var messages: [ChatMessage] = []
        messages.reserveCapacity(accumulator.messages.count)
        for message in accumulator.messages
        where message.sourceIndex != nil || !archivedMessages.contains(message.id) {
            messages.append(message)
        }
        var tools: [ChatTool] = []
        tools.reserveCapacity(accumulator.tools.count)
        for tool in accumulator.tools where !archivedTools.contains(tool.id) {
            tools.append(tool)
        }
        if messages.count != accumulator.messages.count { accumulator.messages = messages }
        if tools.count != accumulator.tools.count { accumulator.tools = tools }
    }

    private mutating func persistArchive(_ record: RunReplyArchive,
                                 to store: ChatDraftStore) -> LocalStoreWriteResult {
        guard let payload = try? JSONEncoder().encode(record) else { return .failed(.encoding) }
        let result = store.saveRunArchive(StoredRunArchive(runID: record.runID, payload: payload))
        guard result.succeeded else { return result }
        archives.append(record)
        archives.sort { ($0.createdAt, $0.runID) < ($1.createdAt, $1.runID) }
        archiveRevision &+= 1
        return result
    }

    mutating func retireRepresentedArchives(in snapshot: ChatSnapshot,
                                            excludingRunID: String?,
                                            from store: ChatDraftStore) -> LocalStoreWriteResult {
        let candidates = archives
        var failure: LocalStoreWriteResult = .ok
        for record in candidates {
            guard record.runID != excludingRunID,
                  record.isRepresented(in: snapshot, competing: candidates) else { continue }
            let result = store.removeRunArchive(runID: record.runID)
            if result.succeeded {
                archives.removeAll { $0.runID == record.runID }
                archiveRevision &+= 1
            }
            else { failure = result }
        }
        return failure
    }
}

struct ConversationPresentation {
    let transcript: ChatTranscript
    let historyFresh: Bool
    let readActivity: ConversationReadActivity
    let confirmedHistoryEnd: Int?
    let archivedRunReplies: [RunReplyArchive]

    init(_ store: inout ConversationStore) {
        transcript = store.projectedPresentation()
        historyFresh = store.historyFresh
        readActivity = store.readActivity
        confirmedHistoryEnd = store.confirmedEnd
        archivedRunReplies = store.archives
    }
}

struct RunReplyArchive: Codable, Sendable {
    let version: Int
    let scope: String
    let sessionID: String
    let receipt: ActiveTurnRecovery?
    var observedRunID: String? = nil
    var runID: String { receipt?.runID ?? observedRunID ?? "" }
    let outcome: RunTerminalStatus?
    var userConfirmedEnded: Bool? = nil
    let createdAt: Double
    let messages: [ChatMessage]
    let tools: [ChatTool]
    var historySettlement: HistoryContentSettlement? = nil

    func valid(scope: String, sessionID: String, runID: String) -> Bool {
        guard self.scope == scope, self.sessionID == sessionID, self.runID == runID,
              !runID.isEmpty, Set(messages.map(\.id)).count == messages.count,
              Set(tools.map(\.id)).count == tools.count else { return false }
        if let receipt {
            guard version == 1 && observedRunID == nil &&
                    receipt.terminalStatus == outcome &&
                    (outcome != nil || userConfirmedEnded == true || historySettlement != nil) else {
                return false
            }
            guard let proof = historySettlement else { return outcome != nil || userConfirmedEnded == true }
            let messageIDs = Set(messages.map(\.id))
            return outcome == nil && userConfirmedEnded != true &&
                proof.historyEnd == receipt.historyEnd &&
                proof.coveredFrom <= proof.userSourceIndex &&
                proof.coveredTo > proof.replySourceIndex &&
                proof.userSourceIndex >= proof.historyEnd &&
                proof.replySourceIndex > proof.userSourceIndex &&
                messageIDs.contains(proof.userMessageID) &&
                messageIDs.contains(proof.replyMessageID)
        }
        let ids = Set(messages.map(\.id))
        return historySettlement == nil &&
            version == 2 && observedRunID == runID && outcome != nil &&
            userConfirmedEnded != true &&
            messages.allSatisfy { $0.role == "assistant" && $0.sourceIndex == nil } &&
            tools.allSatisfy { $0.afterMessageID.map { ids.contains($0) } == true }
    }

    static func capture(scope: String, sessionID: String, receipt: ActiveTurnRecovery,
                        outcome: RunTerminalStatus?, projections: [ChatTranscript],
                        output: String?, userConfirmedEnded: Bool = false) -> Self {
        var messages: [ChatMessage] = []
        var tools: [ChatTool] = []
        for projection in projections {
            for row in projection.messages where row.sourceIndex == nil &&
                !receipt.knownIDs.contains(row.id) {
                guard row.role == "assistant" || row.role == "user" else { continue }
                if let index = messages.firstIndex(where: { $0.id == row.id }) {
                    if row.content.hasPrefix(messages[index].content) {
                        messages[index] = row
                    }
                } else { messages.append(row) }
            }
            let ids = Set(messages.map(\.id))
            let canonicalUser = projection.messages.first {
                $0.role == "user" && $0.sourceIndex != nil && $0.sourceIndex == receipt.historyEnd &&
                    !receipt.knownIDs.contains($0.id) && $0.content == receipt.text &&
                    Set($0.attachmentPaths) == receipt.attachmentPaths
            }?.id
            for var tool in projection.tools {
                guard let anchor = tool.afterMessageID,
                      ids.contains(anchor) || anchor == canonicalUser else { continue }
                if anchor == canonicalUser {
                    tool.afterMessageID = receipt.pendingSendID ?? "archived-user:" + receipt.runID
                }
                if let index = tools.firstIndex(where: { $0.id == tool.id }) {
                    if !tools[index].done || tool.done { tools[index] = tool }
                } else { tools.append(tool) }
            }
        }
        let userID = receipt.pendingSendID ?? "archived-user:" + receipt.runID
        let createdAt = receipt.submittedAt ??
            messages.first(where: { $0.id == userID })?.timestamp ??
            messages.first?.timestamp ?? Date().timeIntervalSince1970
        if !messages.contains(where: { $0.id == userID }) {
            messages.insert(ChatMessage(id: userID, role: "user", content: receipt.text,
                timestamp: createdAt, attachmentPaths: receipt.attachmentPaths.sorted(),
                delivery: .accepted), at: 0)
        }
        if let index = messages.firstIndex(where: { $0.id == userID }) {
            messages[index].delivery = .accepted
        }
        if let output, !output.isEmpty {
            if let index = messages.lastIndex(where: { $0.role == "assistant" }),
               output.hasPrefix(messages[index].content) {
                messages[index].content = output
            } else if !messages.contains(where: { $0.role == "assistant" && $0.content == output }) {
                messages.append(ChatMessage(id: "archived-output:" + receipt.runID,
                    role: "assistant", content: output, timestamp: createdAt))
            }
        }
        return Self(version: 1, scope: scope, sessionID: sessionID, receipt: receipt,
            outcome: outcome, userConfirmedEnded: userConfirmedEnded ? true : nil,
            createdAt: createdAt, messages: messages, tools: tools)
    }

    static func captureHistorySettlement(scope: String, sessionID: String,
                                         receipt: ActiveTurnRecovery,
                                         pages: [ChatSnapshot],
                                         proof: HistoryContentSettlement) -> Self {
        let visible = pages.reversed().flatMap { page in
            page.messages.filter { message in
                guard let index = message.sourceIndex else { return false }
                return index >= proof.userSourceIndex && index <= proof.replySourceIndex
            }
        }
        let visibleIDs = Set(visible.map(\.id))
        let tools = pages.reversed().flatMap(\.tools).filter {
            $0.afterMessageID.map(visibleIDs.contains) == true
        }
        return Self(version: 1, scope: scope, sessionID: sessionID, receipt: receipt,
            outcome: nil, userConfirmedEnded: nil, createdAt: receipt.submittedAt ?? Date().timeIntervalSince1970,
            messages: visible, tools: tools, historySettlement: proof)
    }

    static func captureObserved(scope: String, sessionID: String, runID: String,
                                outcome: RunTerminalStatus, projection: ChatTranscript,
                                output: String?) -> Self {
        var messages = projection.messages.filter {
            $0.role == "assistant" && $0.sourceIndex == nil && $0.id.hasPrefix("streaming:")
        }
        let ids = Set(messages.map(\.id))
        let tools = projection.tools.filter { $0.afterMessageID.map { ids.contains($0) } == true }
        let createdAt = messages.first?.timestamp ?? Date().timeIntervalSince1970
        if let output, !output.isEmpty {
            if let i = messages.lastIndex(where: { output.hasPrefix($0.content) }) {
                messages[i].content = output
            } else if !messages.contains(where: { $0.content == output }) {
                messages.append(ChatMessage(id: "archived-output:" + runID,
                    role: "assistant", content: output, timestamp: createdAt))
            }
        }
        return Self(version: 2, scope: scope, sessionID: sessionID, receipt: nil,
            observedRunID: runID, outcome: outcome, createdAt: createdAt,
            messages: messages, tools: tools)
    }

    private func canonicalUser(in rows: [ChatMessage], tools canonicalTools: [ChatTool]) -> ChatMessage? {
        let users = rows.filter { row in
            row.role == "user" && row.sourceIndex != nil &&
                row.displayKind != "internal_notification" &&
                (receipt.map { saved in
                    !saved.knownIDs.contains(row.id) && row.content == saved.text &&
                    Set(row.attachmentPaths) == saved.attachmentPaths
                } ?? true)
        }
        if let boundary = receipt?.historyEnd {
            let matches = users.filter { $0.sourceIndex == boundary }
            return matches.count == 1 ? matches[0] : nil
        }
        let stableTools = tools.filter {
            $0.done && !$0.id.isEmpty && !$0.id.contains(":message:") &&
                !$0.id.contains(":call:") && !$0.id.contains(":tool-result")
        }
        guard !stableTools.isEmpty else { return nil }
        let candidates = users.filter { user in
            guard let index = rows.firstIndex(where: { $0.id == user.id }) else { return false }
            let turn = [user] + Array(rows.dropFirst(index + 1).prefix { $0.role != "user" })
            let ids = Set(turn.map(\.id))
            return stableTools.allSatisfy { saved in
                let matches = canonicalTools.filter { $0.id == saved.id }
                guard matches.count == 1, let match = matches.first,
                      let anchor = match.afterMessageID, ids.contains(anchor) else { return false }
                return match.done && match.name == saved.name && match.args == saved.args &&
                    match.result == saved.result && match.isError == saved.isError &&
                    match.uncachedResultBytes == nil && match.uncachedArgsBytes == nil
            }
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    private func unambiguousUser(in rows: [ChatMessage], tools canonicalTools: [ChatTool],
                                 competing: [Self]) -> ChatMessage? {
        guard let user = canonicalUser(in: rows, tools: canonicalTools) else { return nil }
        guard !competing.contains(where: { other in
            other.runID != runID &&
                other.canonicalUser(in: rows, tools: canonicalTools)?.id == user.id
        }) else { return nil }
        return user
    }

    func isRepresented(in snapshot: ChatSnapshot, competing: [Self] = []) -> Bool {
        guard snapshot.sessionID == sessionID, !snapshot.readOnly else { return false }
        if receipt == nil && messages.isEmpty && tools.isEmpty { return true }
        guard let canonicalUser = unambiguousUser(in: snapshot.messages,
                  tools: snapshot.tools, competing: competing),
              let boundary = canonicalUser.sourceIndex,
              snapshot.olderOffset <= boundary, snapshot.rawMessageEndIndex > boundary,
              let index = snapshot.messages.firstIndex(where: { $0.id == canonicalUser.id }) else { return false }
        let originalID = receipt.map { $0.pendingSendID ?? "archived-user:" + $0.runID }
        guard messages.filter({ $0.role == "user" }).allSatisfy({ $0.id == originalID }) else { return false }
        let replies = snapshot.messages.dropFirst(index + 1).prefix { $0.role != "user" }
        let assistantRows = messages.filter { $0.role == "assistant" }
        if assistantRows.isEmpty, outcome == .completed, receipt != nil,
           receipt?.terminalAllowsEmptyReply != true, receipt?.commandAllowsEmptyReply != true,
           !replies.contains(where: { $0.role == "assistant" }) { return false }
        var remaining = replies[...]
        var aliases: [String: String] = [:]
        if let originalID { aliases[originalID] = canonicalUser.id }
        for row in assistantRows {
            guard let match = remaining.firstIndex(where: {
                $0.role == "assistant" && $0.content == row.content &&
                    $0.attachmentPaths == row.attachmentPaths
            }) else { return false }
            aliases[row.id] = remaining[match].id
            remaining = remaining.dropFirst(remaining.distance(from: remaining.startIndex, to: match) + 1)
        }
        return tools.allSatisfy { saved in
            snapshot.tools.contains { canonical in
                canonical.id == saved.id && canonical.name == saved.name &&
                    canonical.args == saved.args && canonical.result == saved.result &&
                    canonical.done == saved.done && canonical.isError == saved.isError &&
                    canonical.afterMessageID == saved.afterMessageID.flatMap { aliases[$0] }
            }
        }
    }

    static func project(_ source: ChatTranscript, archives: [Self]) -> ChatTranscript {
        guard !archives.isEmpty else { return source }
        let canonical = source.messages
        var canonicalIndices: [String: Int] = [:]
        canonicalIndices.reserveCapacity(canonical.count)
        for (index, row) in canonical.enumerated() where canonicalIndices[row.id] == nil {
            canonicalIndices[row.id] = index
        }
        var rows = canonical
        var rowIndices = canonicalIndices
        var tools = source.tools
        var toolIndices: [String: Int] = [:]
        toolIndices.reserveCapacity(tools.count)
        for (index, tool) in tools.enumerated() where toolIndices[tool.id] == nil {
            toolIndices[tool.id] = index
        }
        for archive in archives {
            let receipt = archive.receipt
            let originalID = receipt.map { $0.pendingSendID ?? "archived-user:" + $0.runID }
            let user = archive.unambiguousUser(in: canonical, tools: source.tools, competing: archives)
            let ambiguous = user == nil && (receipt == nil || canonical.contains { row in
                guard let receipt else { return false }
                return row.role == "user" && row.sourceIndex != nil &&
                    !receipt.knownIDs.contains(row.id) && row.content == receipt.text &&
                    Set(row.attachmentPaths) == receipt.attachmentPaths
            })
            var aliases: [String: String] = [:]
            var insertion = rows.firstIndex { row in
                if let boundary = receipt?.historyEnd, let index = row.sourceIndex { return index >= boundary }
                if row.sourceIndex == nil, let timestamp = row.timestamp { return timestamp > archive.createdAt }
                return false
            } ?? rows.count
            var replyRows: ArraySlice<ChatMessage> = []
            if let user, let index = canonicalIndices[user.id] {
                if let originalID { aliases[originalID] = user.id }
                replyRows = canonical.dropFirst(index + 1).prefix { $0.role != "user" }
                let last = replyRows.last ?? user
                if let visible = rowIndices[last.id] {
                    insertion = visible + 1
                }
            }
            let assistants = archive.messages.filter { $0.role == "assistant" }
            var remaining = replyRows[...]
            var replyAliases: [String: String] = [:]
            for assistant in assistants {
                guard let index = remaining.firstIndex(where: {
                    $0.role == "assistant" && $0.content == assistant.content &&
                        $0.attachmentPaths == assistant.attachmentPaths
                }) else { replyAliases.removeAll(); break }
                replyAliases[assistant.id] = remaining[index].id
                remaining = remaining.dropFirst(remaining.distance(from: remaining.startIndex, to: index) + 1)
            }
            aliases.merge(replyAliases) { first, _ in first }
            for var row in archive.messages {
                if ambiguous && row.displayKind == nil {
                    row.displayKind = "local_unlinked_archive"
                }
                if let index = rowIndices[row.id] {
                    if row.content.hasPrefix(rows[index].content) { rows[index] = row }
                    insertion = max(insertion, index + 1)
                } else if aliases[row.id] == nil {
                    rows.insert(row, at: min(insertion, rows.count))
                    var shifted: [String: Int] = [:]
                    shifted.reserveCapacity(rowIndices.count + 1)
                    for (id, existing) in rowIndices {
                        shifted[id] = existing >= insertion ? existing + 1 : existing
                    }
                    rowIndices = shifted
                    rowIndices[row.id] = insertion
                    insertion += 1
                }
            }
            for var tool in archive.tools where toolIndices[tool.id] == nil {
                if let anchor = tool.afterMessageID, let alias = aliases[anchor] {
                    tool.afterMessageID = alias
                }
                tools.append(tool)
                toolIndices[tool.id] = tools.count - 1
            }
        }
        var result = source
        if rows != source.messages { result.messages = rows }
        if tools != source.tools { result.tools = tools }
        return result
    }
}

extension ConversationStore {
    static func historyPrefix(for snap: ChatSnapshot, source: ChatTranscript, preserve: Bool,
                              confirmedHistoryEnd: Int?, isCached: Bool)
        -> (messages: [ChatMessage], tools: [ChatTool]) {
        var earlierMessages: [ChatMessage] = []
        var earlierTools: [ChatTool] = []
        let canonical = source.messages.compactMap { message -> (Int, ChatMessage)? in
            guard let index = message.sourceIndex else { return nil }
            return (index, message)
        }
        let oldCanonical = canonical.map(\.1)
        let oldByIndex = Dictionary(canonical.map { ($0.0, $0.1.id) },
                                    uniquingKeysWith: { first, _ in first })
        let overlapsAgree = snap.messages.allSatisfy { message in
            guard let index = message.sourceIndex, let oldID = oldByIndex[index] else { return true }
            return oldID == message.id
        }
        let contiguous = confirmedHistoryEnd.map {
            snap.olderOffset <= $0 && snap.rawMessageEndIndex >= $0
        } ?? false
        if preserve && !isCached && contiguous && overlapsAgree {
            earlierMessages = oldCanonical.filter {
                ($0.sourceIndex ?? Int.max) < snap.olderOffset
                    && !$0.id.hasPrefix("local-") && !$0.id.hasPrefix("streaming:")
            }
            let anchors = Set(earlierMessages.map(\.id))
            let newToolIDs = Set(snap.tools.map(\.id))
            earlierTools = source.tools.filter { tool in
                !newToolIDs.contains(tool.id) && tool.afterMessageID.map { anchors.contains($0) } == true
            }
        }
        return (earlierMessages, earlierTools)
    }

}

extension ConversationStore {
    struct HistoryApplication {
        let earlierMessages: [ChatMessage]
        let earlierTools: [ChatTool]
        let olderOffset: Int
        let olderLimitReached: Bool
        let readOnly: Bool
        let model: String?
        let provider: String?
    }

    enum UnverifiedHistoryApplication {
        case rejected
        case unchanged
        case applied(HistoryApplication)
    }

    mutating func warmup(
        from cached: ChatHistoryRecord?,
        maxMessages: Int,
        sessionID: String
    ) -> Int? {
        guard let cached, cached.sessionID == sessionID,
              accumulator.messages.isEmpty, accumulator.tools.isEmpty else { return nil }
        accumulator = ChatTranscript()
        accumulator.messages = Array(cached.messages.suffix(maxMessages))
        let visibleIDs = Set(accumulator.messages.map(\.id))
        accumulator.tools = Array(cached.tools.filter {
            $0.afterMessageID.map { visibleIDs.contains($0) } ?? true
        }.suffix(maxMessages))
        accumulator.usage = cached.usage
        readActivity = .cached(savedAt: cached.savedAt,
            syncing: readActivity.isSyncing)
        return accumulator.messages.first?.sourceIndex ?? cached.olderOffset
    }

    mutating func applyHistoryPrefix(
        for snap: ChatSnapshot,
        preserve: Bool
    ) -> (messages: [ChatMessage], tools: [ChatTool]) {
        Self.historyPrefix(
            for: snap, source: accumulator, preserve: preserve,
            confirmedHistoryEnd: confirmedEnd, isCached: readActivity.cachedSince != nil)
    }

    private mutating func applyHistoryPage(
        _ snap: ChatSnapshot,
        preserve: Bool,
        cursorPresent: Bool,
        activeRunID: String?,
        previousOffset: Int,
        olderLimitReached: Bool,
        maxMessages: Int,
        confirmedEnd: Int? = nil
    ) -> HistoryApplication {
        let previousConfirmedEnd = self.confirmedEnd
        if let confirmedEnd { self.confirmedEnd = confirmedEnd }
        defer { self.confirmedEnd = previousConfirmedEnd }
        let applied = applyHistory(
            snap, preserveLoadedOlder: preserve,
            cursorPresent: cursorPresent, activeRunID: activeRunID,
            previousOffset: previousOffset, olderLimitReached: olderLimitReached,
            maxMessages: maxMessages)
        if cursorPresent,
           snap.activeStreamID == nil || snap.activeStreamID != activeRunID || accumulator.terminal {
            accumulator.lastEventID = nil
        }
        return applied
    }

    mutating func synchronize(
        _ snap: ChatSnapshot,
        preserve: Bool,
        cursorPresent: Bool,
        activeRunID: String?,
        previousOffset: Int,
        olderLimitReached: Bool,
        maxMessages: Int,
        confirmedEnd: Int? = nil
    ) -> (record: ChatHistoryRecord, applied: HistoryApplication) {
        let applied = applyHistoryPage(
            snap, preserve: preserve, cursorPresent: cursorPresent,
            activeRunID: activeRunID, previousOffset: previousOffset,
            olderLimitReached: olderLimitReached, maxMessages: maxMessages,
            confirmedEnd: confirmedEnd)
        let record = recordConfirmedHistory(
            snap, earlierMessages: applied.earlierMessages,
            earlierTools: applied.earlierTools, olderOffset: applied.olderOffset,
            end: confirmedEnd)
        return (record, applied)
    }

    mutating func recordProjectedHistory(
        _ snap: ChatSnapshot,
        transcript: ChatTranscript,
        olderOffset: Int,
        fresh: Bool
    ) -> ChatHistoryRecord {
        recordConfirmedHistory(
            snap, earlierMessages: [], earlierTools: [],
            olderOffset: olderOffset,
            messages: transcript.messages, tools: transcript.tools,
            fresh: fresh)
    }

    private mutating func applyHistory(
        _ snap: ChatSnapshot,
        preserveLoadedOlder: Bool,
        cursorPresent: Bool,
        activeRunID: String?,
        previousOffset: Int,
        olderLimitReached: Bool,
        maxMessages: Int
    ) -> HistoryApplication {
        let wasCached = readActivity.cachedSince != nil
        let (earlierMessages, earlierTools) = Self.historyPrefix(
            for: snap, source: accumulator, preserve: preserveLoadedOlder,
            confirmedHistoryEnd: confirmedEnd, isCached: wasCached)
        let keepsAccumulator = !wasCached && cursorPresent &&
            snap.activeStreamID != nil && snap.activeStreamID == activeRunID &&
            !accumulator.terminal
        if wasCached || !cursorPresent || snap.activeStreamID == nil ||
            snap.activeStreamID != activeRunID || accumulator.terminal {
            let previousUsage = wasCached ? nil : accumulator.usage
            let wasTerminal = accumulator.terminal
            let carriedNotices = accumulator.notices
            accumulator = ChatTranscript()
            accumulator.notices = carriedNotices
            accumulator.usage = previousUsage
            accumulator.messages = earlierMessages + snap.messages
            accumulator.tools = earlierTools + snap.tools
            if wasTerminal { accumulator.terminal = true }
        }
        accumulator.usage = accumulator.usage?.merging(snap.usage) ?? snap.usage
        var nextOffset = !earlierMessages.isEmpty || keepsAccumulator
            ? min(previousOffset, snap.olderOffset) : snap.olderOffset
        let trimmed = Self.trim(
            accumulator: &accumulator, olderOffset: &nextOffset,
            maxMessages: maxMessages)
        var nextLimitReached = olderLimitReached
        if accumulator.messages.count < maxMessages { nextLimitReached = false }
        return HistoryApplication(
            earlierMessages: earlierMessages, earlierTools: earlierTools,
            olderOffset: nextOffset, olderLimitReached: nextLimitReached || trimmed,
            readOnly: snap.readOnly, model: snap.model, provider: snap.modelProvider)
    }

    mutating func applyUnverifiedHistory(
        _ snap: ChatSnapshot,
        currentOffset: Int,
        maxMessages: Int
    ) -> UnverifiedHistoryApplication {
        let existing = accumulator.messages
        let oldTail = existing.last?.sourceIndex
        if let oldTail {
            guard snap.rawMessageEndIndex > oldTail else { return .rejected }
            let oldByIndex = Dictionary(existing.compactMap { message in
                message.sourceIndex.map { ($0, message.id) }
            }, uniquingKeysWith: { first, _ in first })
            let newByIndex = Dictionary(snap.messages.compactMap { message in
                message.sourceIndex.map { ($0, message.id) }
            }, uniquingKeysWith: { first, _ in first })
            guard snap.messages.allSatisfy({ message in
                guard let index = message.sourceIndex, let oldID = oldByIndex[index] else { return true }
                return oldID == message.id
            }), existing.allSatisfy({ message in
                guard let index = message.sourceIndex, index >= snap.olderOffset else { return true }
                return newByIndex[index] == message.id
            }) else { return .rejected }
        }
        let contiguous = oldTail.map { snap.olderOffset <= $0 + 1 } ?? false
        let prefix = contiguous ? existing.filter {
            ($0.sourceIndex ?? Int.max) < snap.olderOffset
        } : []
        let prefixIDs = Set(prefix.map(\.id))
        let incomingIDs = Set(snap.tools.map(\.id))
        let prefixTools = accumulator.tools.filter { tool in
            !incomingIDs.contains(tool.id) && tool.afterMessageID.map { prefixIDs.contains($0) } == true
        }
        let messages = prefix + snap.messages
        let tools = prefixTools + snap.tools
        let messagesChanged = accumulator.messages != messages
        let toolsChanged = accumulator.tools != tools
        var nextOffset = prefix.isEmpty ? snap.olderOffset : min(currentOffset, snap.olderOffset)
        guard messagesChanged || toolsChanged || accumulator.usage != snap.usage ||
                currentOffset != nextOffset || readActivity.cachedSince != nil else {
            return .unchanged
        }
        if messagesChanged { accumulator.messages = messages }
        if toolsChanged { accumulator.tools = tools }
        if accumulator.usage != snap.usage { accumulator.usage = snap.usage }
        let trimmed = Self.trim(
            accumulator: &accumulator, olderOffset: &nextOffset,
            maxMessages: maxMessages)
        if readActivity.cachedSince != nil { readActivity = .idle }
        return .applied(HistoryApplication(
            earlierMessages: prefix, earlierTools: prefixTools,
            olderOffset: nextOffset, olderLimitReached: trimmed,
            readOnly: snap.readOnly, model: snap.model, provider: snap.modelProvider))
    }

    mutating func recordConfirmedHistory(
        _ snap: ChatSnapshot,
        earlierMessages: [ChatMessage],
        earlierTools: [ChatTool],
        olderOffset: Int,
        end: Int? = nil,
        messages: [ChatMessage]? = nil,
        tools: [ChatTool]? = nil,
        fresh: Bool = true
    ) -> ChatHistoryRecord {
        var record = ChatHistoryRecord(snapshot: snap)
        if let messages { record.messages = messages }
        if let tools { record.tools = tools }
        if !earlierMessages.isEmpty {
            record.messages.insert(contentsOf: earlierMessages, at: 0)
            record.tools.insert(contentsOf: earlierTools, at: 0)
        }
        if messages != nil { record.olderOffset = olderOffset }
        else if !earlierMessages.isEmpty { record.olderOffset = olderOffset }
        confirmedHistory = record
        confirmedEnd = end ?? snap.rawMessageEndIndex
        historyFresh = fresh
        return record
    }

    private static func trim(
        accumulator: inout ChatTranscript,
        olderOffset: inout Int,
        maxMessages: Int,
        maxBytes: Int = .max
    ) -> Bool {
        let count = accumulator.messages.count
        var remainingBytes = accumulator.messages.reduce(0) { $0 + cost($1) }
            + accumulator.tools.reduce(0) { $0 + cost($1) }
        guard count > maxMessages || remainingBytes > maxBytes else { return false }
        var toolBytesByAnchor: [String: Int] = [:]
        for tool in accumulator.tools {
            if let anchor = tool.afterMessageID {
                toolBytesByAnchor[anchor, default: 0] += cost(tool)
            }
        }
        var removedMessages = 0
        while count - removedMessages > 1 &&
              (count - removedMessages > maxMessages || remainingBytes > maxBytes) {
            let oldest = accumulator.messages[removedMessages]
            remainingBytes -= cost(oldest) + (toolBytesByAnchor[oldest.id] ?? 0)
            removedMessages += 1
        }
        if removedMessages > 0 { accumulator.messages.removeFirst(removedMessages) }
        let kept = Set(accumulator.messages.map(\.id))
        accumulator.tools = accumulator.tools.filter { tool in
            guard let anchor = tool.afterMessageID else { return true }
            return kept.contains(anchor)
        }
        var removedTools = 0
        if remainingBytes > maxBytes && accumulator.tools.count > 1 {
            for tool in accumulator.tools.dropLast() where remainingBytes > maxBytes {
                remainingBytes -= cost(tool)
                removedTools += 1
            }
            if removedTools > 0 { accumulator.tools.removeFirst(removedTools) }
        }
        if let first = accumulator.messages.first?.sourceIndex {
            olderOffset = max(olderOffset, first)
        }
        return removedMessages > 0 || removedTools > 0
    }

    mutating func trim(maxMessages: Int, maxBytes: Int, olderOffset: inout Int) {
        _ = Self.trim(accumulator: &accumulator, olderOffset: &olderOffset,
                      maxMessages: maxMessages, maxBytes: maxBytes)
    }

    private static func cost(_ message: ChatMessage) -> Int {
        160 + message.id.utf8.count + message.content.utf8.count +
            message.attachmentPaths.reduce(0) { $0 + $1.utf8.count }
    }

    private static func cost(_ tool: ChatTool) -> Int {
        160 + tool.id.utf8.count + tool.name.utf8.count + tool.args.utf8.count +
            tool.result.utf8.count + (tool.afterMessageID?.utf8.count ?? 0)
    }
}

enum ConversationReadActivity: Equatable {
    case idle
    case initial
    case refresh
    case cached(savedAt: Date, syncing: Bool)

    var isSyncing: Bool {
        switch self {
        case .initial, .refresh: return true
        case .cached(_, let syncing): return syncing
        case .idle: return false
        }
    }
    var cachedSince: Date? {
        if case .cached(let savedAt, _) = self { return savedAt }
        return nil
    }
}
