import Foundation

extension ChatQueuedTurn {
    var localMessageID: String { "local-outbox-" + id }
    var isUnsubmittedAdmission: Bool { state == .queued }
}

/// Compatibility view for recovery code that still reasons about one POST.
struct OutboxPendingSend: Codable, Equatable {
    struct ReplyCandidate: Equatable {
        let user: ChatMessage
        let reply: ChatMessage
    }

    struct EndConfirmation: Equatable {
        let pending: OutboxPendingSend
        let candidate: ReplyCandidate?
    }

    let id: String
    let text: String
    let attachments: [ChatAttachmentPayload]
    let composerText: String
    let historyEnd: Int?
    let knownIDs: Set<String>
    let createdAt: Double
    let origin: ChatSendOrigin
    var hiddenFromTranscript: Bool? = nil
    var queuedTurnID: String? = nil
    var submissionKey: String? = nil
    var reasoningEffort: String? = nil

    func resolution(in snapshot: ChatSnapshot) -> PendingReconcileResult {
        resolution(in: [snapshot])
    }

    func deliveryEvidence(in pages: [ChatSnapshot]) -> PendingReconcileResult {
        DeliveryReconciliationPolicy.resolve(
            text: text,
            attachments: attachments,
            historyEnd: historyEnd,
            knownIDs: knownIDs,
            pages: pages)
    }

    func resolution(in pages: [ChatSnapshot]) -> PendingReconcileResult {
        submissionKey == nil ? deliveryEvidence(in: pages) : .failed
    }

    func replyCandidateForConfirmation(in head: ChatSnapshot) -> ReplyCandidate? {
        guard historyEnd == nil, submissionKey != nil, attachments.isEmpty,
              !head.readOnly, head.activeRunEvidence == .absent
        else { return nil }
        let rows = head.messages
        let anchor = rows.lastIndex { $0.sourceIndex != nil && knownIDs.contains($0.id) }
        let matching = rows.indices.filter { index in
            let row = rows[index]
            let newer = anchor.map { $0 < index }
                ?? (row.timestamp.map { $0.isFinite && $0 >= floor(createdAt) } == true)
            return newer
                && row.role == "user"
                && row.sourceIndex != nil
                && row.displayKind != "internal_notification"
                && !knownIDs.contains(row.id)
                && row.attachmentPaths.isEmpty
                && row.content.trimmingCharacters(in: .whitespacesAndNewlines) == text
        }
        guard matching.count == 1,
              let index = matching.first,
              let reply = rows.dropFirst(index + 1).prefix(while: { $0.role != "user" }).last,
              reply.role == "assistant",
              reply.sourceIndex != nil,
              !knownIDs.contains(reply.id),
              ChatRenderableText.hasVisibleContent(reply.content)
        else { return nil }
        return ReplyCandidate(user: rows[index], reply: reply)
    }
}

extension OutboxPendingSend {
    init?(queuedTurn: ChatQueuedTurn) {
        guard queuedTurn.state == .submitting
                || queuedTurn.state == .ambiguous
                || queuedTurn.state == .rejected,
              queuedTurn.steerRunID == nil,
              let createdAt = queuedTurn.submittedAt,
              createdAt.isFinite,
              createdAt > 0,
              queuedTurn.knownIDs.count <= ChatQueuedTurn.maximumKnownIDs
        else { return nil }
        self.init(
            id: queuedTurn.localMessageID,
            text: queuedTurn.text,
            attachments: queuedTurn.attachments,
            composerText: queuedTurn.composerText,
            historyEnd: queuedTurn.historyEnd,
            knownIDs: queuedTurn.knownIDs,
            createdAt: createdAt,
            origin: queuedTurn.origin,
            hiddenFromTranscript: nil,
            queuedTurnID: queuedTurn.id,
            submissionKey: queuedTurn.submissionKey,
            reasoningEffort: queuedTurn.admittedReasoningEffort)
    }
}

enum OutboxDeliveryDisposition: Equatable, Sendable {
    case none, reconciling, awaitingDecision, acceptedUnretired, absent

    var unresolved: Bool {
        switch self {
        case .reconciling, .awaitingDecision, .acceptedUnretired: true
        case .none, .absent: false
        }
    }

    var label: String {
        switch self {
        case .none: "none"
        case .reconciling: "reconciling"
        case .awaitingDecision: "awaitingDecision"
        case .acceptedUnretired: "acceptedUnretired"
        case .absent: "absent"
        }
    }
}

enum OutboxStorageHealth: Equatable, Sendable {
    case ok
    case degraded(reason: String)

    var label: String { self == .ok ? "ok" : "degraded" }
}

struct OutboxTimelineOverlay {
    private var cachedStructure: UUID?
    private var cachedEntries: [ChatQueuedTurn] = []
    private var cachedAcceptedReceipt: ActiveTurnRecovery?
    private var cachedRows: [ChatMessage] = []

    mutating func rows(outbox: OutboxPresentation, transcript: ChatTranscript) -> [ChatMessage] {
        let structure = transcript.transcriptStructureID
        let accepted = outbox.acceptedReceipt
        if let structure,
           structure == cachedStructure,
           outbox.entries == cachedEntries,
           accepted == cachedAcceptedReceipt
        {
            return cachedRows
        }
        cachedStructure = structure
        cachedEntries = outbox.entries
        cachedAcceptedReceipt = accepted
        cachedRows = outbox.displayMessages(excluding: transcript.messages)
        return cachedRows
    }

    mutating func rows(outbox: MessageOutbox, transcript: ChatTranscript) -> [ChatMessage] {
        rows(outbox: OutboxPresentation(outbox), transcript: transcript)
    }
}

/// Durable, FIFO Outbox. The array is the complete user-message ledger: a POST
/// updates its row from `sending` to `sent`, while a failed or unknown row is
/// retained as evidence and never selected again without an explicit repair.
struct MessageOutbox: Equatable {
    struct Admission {
        let turn: ChatQueuedTurn
        let entries: [ChatQueuedTurn]
    }

    enum QueueMutation: Equatable {
        case rejected(QueueMutationRejection)
        case replacement([ChatQueuedTurn])
    }

    enum QueueMutationRejection: Equatable {
        case missing, protected, invalid, conflicting
    }

    private(set) var entries: [ChatQueuedTurn] = []
    var disposition: OutboxDeliveryDisposition = .none
    var submissionInFlight = false
    var dispatchInFlight = false
    var dispatchRequestedWhileInFlight = false
    var editingTurnID: String?
    var userPaused = false
    var recoveryPaused = false
    var saveFailed = false
    var clearRefusal: String?
    var storageHealth: OutboxStorageHealth = .ok
    private(set) var attachmentOwnershipUnverified = false
    private(set) var staleStageTurnIDs: Set<String> = []
    private(set) var unresolvedStageFiles: Set<String> = []
    private(set) var stageInspectionFailed = false
    private var compatibilityPending: OutboxPendingSend?
    var acceptedReceipt: ActiveTurnRecovery?

    var stageCleanupFailed: Bool {
        stageInspectionFailed || !staleStageTurnIDs.isEmpty || !unresolvedStageFiles.isEmpty
    }
    var stageCleanupBlocksNetworkMutation: Bool {
        stageInspectionFailed || !unresolvedStageFiles.isEmpty
    }
    var storageNeedsAttention: Bool {
        storageHealth != .ok || attachmentOwnershipUnverified || stageCleanupFailed
    }
    var blocksLocalNetworkMutation: Bool {
        storageHealth != .ok || attachmentOwnershipUnverified || stageCleanupBlocksNetworkMutation
    }
    var hasUnresolvedDelivery: Bool {
        disposition == .acceptedUnretired || disposition == .reconciling
    }
    var blocksNetworkMutation: Bool {
        hasUnresolvedDelivery || blocksLocalNetworkMutation
    }
    func automaticDispatchPaused(pausePersistenceFailed: Bool, deferringRunRecovery: Bool = false) -> Bool {
        userPaused || pausePersistenceFailed || (recoveryPaused && !deferringRunRecovery)
    }

    func preparingAdmission(
        id: String,
        text: String,
        attachments: [ChatAttachmentPayload],
        composerText: String,
        origin: ChatSendOrigin,
        activeRunID: String?,
        historyEnd: Int?,
        knownIDs: Set<String>,
        submissionKey: String?,
        reasoningEffort: String?,
        steerRunID: String?,
        stagedAttachments: [OutboxAttachmentReference]
    ) -> Admission? {
        guard entries.count < ChatQueuedTurn.maximumCount,
              !entries.contains(where: { $0.id == id })
        else { return nil }
        let now = Date().timeIntervalSince1970
        let turn = ChatQueuedTurn(
            id: id,
            text: text,
            attachments: attachments,
            composerText: composerText,
            origin: origin,
            automaticAfterStreamID: nil,
            delivery: steerRunID == nil ? .waiting : .submitting,
            historyEnd: historyEnd,
            knownIDs: knownIDs,
            submittedAt: steerRunID == nil ? nil : now,
            submissionKey: submissionKey ?? RunSubmissionIdentity.make(),
            admittedAt: now,
            admittedReasoningEffort: reasoningEffort,
            steerRunID: steerRunID,
            stagedAttachments: stagedAttachments)
        return Admission(turn: turn, entries: entries + [turn])
    }

    mutating func restore(_ snapshot: [ChatQueuedTurn]) {
        entries = snapshot.map { original in
            var turn = original
            if turn.state == .submitting {
                _ = turn.markAmbiguous()
            }
            turn.admittedAt = turn.admittedAt ?? turn.submittedAt ?? Date().timeIntervalSince1970
            if turn.state == .queued { turn.submissionKey = turn.submissionKey ?? RunSubmissionIdentity.make() }
            turn.automaticAfterStreamID = nil
            return turn
        }
    }

    var requiresRecoveryPauseAfterRestore: Bool { false }

    mutating func failClosedAfterPersistenceFailure(id: String) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        _ = entries[index].markAmbiguous()
    }

    func indexOfSteerableTurn(_ id: String) -> Int? {
        entries.firstIndex {
            $0.id == id
                && $0.state == .queued
                && $0.origin == .userInput
                && $0.attachments.isEmpty
                && $0.stagedAttachments.isEmpty
                && !$0.text.isEmpty
        }
    }

    func removingQueuedTurn(id: String) -> QueueMutation {
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            return .rejected(.missing)
        }
        guard !entries[index].state.protectsOriginalRequest,
              acceptedReceipt?.queuedTurnID != id
        else { return .rejected(.protected) }
        var next = entries
        next.remove(at: index)
        return .replacement(next)
    }

    func editingQueuedTurn(id: String, composerText: String, attachmentOnlyText: String) -> QueueMutation {
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            return .rejected(.missing)
        }
        guard let edited = entries[index].edited(composerText: composerText, attachmentOnlyText: attachmentOnlyText) else {
            return .rejected(.invalid)
        }
        var next = entries
        next[index] = edited
        return .replacement(next)
    }

    func updatingQueuedTurn(id: String, text: String) -> QueueMutation {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .rejected(.invalid) }
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            return .rejected(.missing)
        }
        switch entries[index].state {
        case .submitting, .accepted, .delivered:
            return .rejected(.protected)
        case .ambiguous:
            return .rejected(.conflicting)
        case .rejected, .queued:
            break
        }
        var next = entries
        next[index].text = trimmed
        next[index].composerText = trimmed
        next[index].origin = .userInput
        guard next[index].retryAfterRejection(
            submissionKey: RunSubmissionIdentity.make(),
            at: Date().timeIntervalSince1970)
        else { return .rejected(.invalid) }
        next[index].automaticAfterStreamID = nil
        next[index].historyEnd = nil
        next[index].knownIDs = []
        next[index].steerRunID = nil
        next[index].terminalStatus = nil
        next[index].terminalAllowsEmptyReply = nil
        next[index].commandAllowsEmptyReply = nil
        return .replacement(next)
    }

    func movingQueuedTurn(id: String, before targetID: String) -> QueueMutation {
        guard id != targetID else { return .rejected(.invalid) }
        guard !entries.contains(where: { $0.state.protectsOriginalRequest }) else {
            return .rejected(.protected)
        }
        guard let source = entries.firstIndex(where: {
            $0.id == id && $0.state != .accepted && $0.state != .delivered
        }),
              let target = entries.firstIndex(where: { $0.id == targetID })
        else { return .rejected(.missing) }
        var next = entries
        let turn = next.remove(at: source)
        next.insert(turn, at: source < target ? target - 1 : target)
        return .replacement(next)
    }

    func replacingQueuedTurns(_ turns: [ChatQueuedTurn]) -> QueueMutation {
        guard turns.count <= ChatQueuedTurn.maximumCount,
              Set(turns.map(\.id)).count == turns.count
        else { return .rejected(.invalid) }
        let protectedRows = entries.filter { $0.state.protectsOriginalRequest }
        guard protectedRows.allSatisfy({ original in turns.contains(where: { $0 == original }) }) else {
            return .rejected(.protected)
        }
        return .replacement(turns)
    }

    mutating func commit(_ next: [ChatQueuedTurn], to store: ChatDraftStore?) -> LocalStoreWriteResult {
        let result = Self.persist(next, to: store)
        saveFailed = !result.succeeded
        guard result.succeeded else {
            markStorageFailure(result)
            return result
        }
        let previousStages = Set(entries.filter { !$0.stagedAttachments.isEmpty }.map(\.id))
        let nextStages = Set(next.filter { !$0.stagedAttachments.isEmpty }.map(\.id))
        let released = previousStages.subtracting(nextStages)
        entries = next
        guard let store else {
            staleStageTurnIDs.formUnion(released)
            return .ok
        }
        guard store.supportsProtectedOutboxAttachments else { return .ok }
        _ = reconcileAttachmentStages(sessionID: store.sessionID, to: store, releasedTurnIDs: released)
        return .ok
    }

    var pendingSend: OutboxPendingSend? {
        entries.first(where: { $0.state == .submitting }).flatMap(OutboxPendingSend.init(queuedTurn:))
            ?? compatibilityPending
    }

    mutating func restorePending(_ pending: OutboxPendingSend?) {
        compatibilityPending = pending
    }

    mutating func restoreAccepted(_ receipt: ActiveTurnRecovery?) {
        acceptedReceipt = receipt
    }

    mutating func clearPending(expectedID: String, in store: ChatDraftStore?) -> LocalStoreWriteResult {
        guard let pending = pendingSend, pending.id == expectedID else {
            return .failed(.corruptFile)
        }
        if compatibilityPending?.id == expectedID { compatibilityPending = nil }
        let result = store?.savePending(nil) ?? .ok
        if !result.succeeded {
            markStorageFailure(result, pauseForRecovery: true)
        }
        return result
    }

    mutating func replaceAccepted(_ receipt: ActiveTurnRecovery, in store: ChatDraftStore?) -> LocalStoreWriteResult {
        let clearsMatchingPending = pendingBelongsTo(receipt)
        var next = entries
        if let index = indexOfRecord(for: receipt) {
            guard next[index].recordAcceptedRun(receipt.runID) else {
                return .failed(.corruptFile)
            }
            next[index].submissionKey = next[index].submissionKey ?? receipt.submissionKey
            next[index].submittedAt = next[index].submittedAt ?? receipt.submittedAt
            next[index].historyEnd = receipt.historyEnd ?? next[index].historyEnd
            next[index].knownIDs = receipt.knownIDs
            next[index].terminalStatus = receipt.terminalStatus
            next[index].terminalAllowsEmptyReply = receipt.terminalAllowsEmptyReply
            next[index].commandAllowsEmptyReply = receipt.commandAllowsEmptyReply
        } else {
            next.append(record(for: receipt))
        }
        let result = commit(next, to: store)
        guard result.succeeded else { return result }
        acceptedReceipt = receipt
        let pending = clearsMatchingPending ? (store?.savePending(nil) ?? .ok) : .ok
        guard pending.succeeded else {
            markStorageFailure(pending, pauseForRecovery: false)
            return pending
        }
        if clearsMatchingPending { compatibilityPending = nil }
        let active = store?.saveActiveRun(nil) ?? .ok
        if !active.succeeded {
            markStorageFailure(active, pauseForRecovery: false)
        }
        return active
    }

    mutating func clearAccepted(expected receipt: ActiveTurnRecovery, in store: ChatDraftStore?) -> LocalStoreWriteResult {
        guard acceptedReceipt == receipt else { return .failed(.corruptFile) }
        let clearsMatchingPending = pendingBelongsTo(receipt)
        var next = entries
        if let index = indexOfRecord(for: receipt) { next.remove(at: index) }
        let result = commit(next, to: store)
        guard result.succeeded else {
            markStorageFailure(result, pauseForRecovery: false)
            return result
        }
        acceptedReceipt = nil
        if clearsMatchingPending {
            let pending = store?.savePending(nil) ?? .ok
            guard pending.succeeded else {
                markStorageFailure(pending, pauseForRecovery: false)
                return pending
            }
            compatibilityPending = nil
        }
        let legacy = store?.saveActiveRun(nil) ?? .ok
        if !legacy.succeeded { markStorageFailure(legacy, pauseForRecovery: false) }
        return legacy
    }

    func acceptedReceipt(
        runID: String,
        historyEnd: Int?,
        knownIDs: Set<String>,
        text: String,
        attachments: [ChatAttachmentPayload],
        pendingSend: OutboxPendingSend,
        command: ChatSlashCommand.Match?
    ) -> ActiveTurnRecovery {
        var receipt = ActiveTurnRecovery(
            runID: runID,
            historyEnd: historyEnd,
            knownIDs: knownIDs,
            text: text,
            attachmentPaths: Set(attachments.map(\.path)),
            pendingSendID: pendingSend.id,
            queuedTurnID: pendingSend.queuedTurnID,
            submissionKey: pendingSend.submissionKey,
            submittedAt: pendingSend.createdAt)
        if let command, attachments.isEmpty {
            switch command.kind {
            case .compress, .reset:
                receipt.commandAllowsEmptyReply = true
            case .other:
                break
            }
        }
        return receipt
    }

    mutating func acknowledgeDelivered(_ pending: OutboxPendingSend, in store: ChatDraftStore?) -> LocalStoreWriteResult {
        guard let id = pending.queuedTurnID,
              let index = entries.firstIndex(where: { $0.id == id }),
              entries[index].state == .ambiguous || entries[index].state == .accepted,
              entries[index].submissionKey == pending.submissionKey
        else { return .ok }
        var next = entries
        guard next[index].markDelivered() else { return .failed(.corruptFile) }
        return commit(next, to: store)
    }

    mutating func settleAccepted(
        _ receipt: ActiveTurnRecovery,
        in store: ChatDraftStore?
    ) -> (result: LocalStoreWriteResult, failedRecord: LocalDataRecord?) {
        guard acceptedReceipt == receipt || acceptedReceipt?.runID == receipt.runID else {
            return (.failed(.corruptFile), .activeRun)
        }
        let clearsMatchingPending = pendingBelongsTo(receipt)
        var next = entries
        guard let index = indexOfRecord(for: receipt) else {
            return (.ok, nil)
        }
        guard next[index].submissionKey == receipt.submissionKey else {
            return (.failed(.corruptFile), .queuedTurns)
        }
        guard next[index].recordAcceptedRun(receipt.runID) else {
            return (.failed(.corruptFile), .queuedTurns)
        }
        next[index].terminalStatus = receipt.terminalStatus
        next[index].terminalAllowsEmptyReply = receipt.terminalAllowsEmptyReply
        next[index].commandAllowsEmptyReply = receipt.commandAllowsEmptyReply
        let result = commit(next, to: store)
        guard result.succeeded else { return (result, .queuedTurns) }
        let legacy = clearsMatchingPending ? (store?.savePending(nil) ?? .ok) : .ok
        if clearsMatchingPending, legacy.succeeded { compatibilityPending = nil }
        return (legacy, legacy.succeeded ? nil : .pendingSend)
    }

    private func pendingBelongsTo(_ receipt: ActiveTurnRecovery) -> Bool {
        guard let pending = pendingSend else { return true }
        if let queuedTurnID = pending.queuedTurnID {
            return queuedTurnID == receipt.queuedTurnID
        }
        return pending.id == receipt.pendingSendID
    }

    func markingUncertain(id: String) -> [ChatQueuedTurn]? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        var next = entries
        guard next[index].markAmbiguous() else { return nil }
        return next
    }

    mutating func parkUnresolvedAcceptedRun(
        id: String,
        runID: String,
        in store: ChatDraftStore?
    ) -> LocalStoreWriteResult {
        guard let index = entries.firstIndex(where: {
            $0.id == id && $0.acceptedRunID == runID
        }) else { return .failed(.corruptFile) }
        var next = entries
        guard next[index].recordAmbiguousRun(runID) else {
            return .failed(.corruptFile)
        }
        let result = commit(next, to: store)
        guard result.succeeded else { return result }
        acceptedReceipt = nil
        let active = store?.saveActiveRun(nil) ?? .ok
        if !active.succeeded { markStorageFailure(active, pauseForRecovery: false) }
        return active
    }

    /// Retain an accepted Run as evidence on its own message row, then release
    /// the legacy session-level receipt. A later message may use a different
    /// idempotency key while this Run remains independently observable. The
    /// original POST is never replayed.
    mutating func archiveAcceptedReceiptAsMessage(
        _ receipt: ActiveTurnRecovery,
        in store: ChatDraftStore?
    ) -> LocalStoreWriteResult {
        guard acceptedReceipt == receipt else { return .failed(.corruptFile) }
        var next = entries
        if let index = indexOfRecord(for: receipt) {
            guard next[index].recordAcceptedRun(receipt.runID) else {
                return .failed(.corruptFile)
            }
            next[index].submissionKey = next[index].submissionKey ?? receipt.submissionKey
            next[index].submittedAt = next[index].submittedAt ?? receipt.submittedAt
            next[index].historyEnd = receipt.historyEnd ?? next[index].historyEnd
            next[index].knownIDs = receipt.knownIDs
            next[index].terminalStatus = receipt.terminalStatus
            next[index].terminalAllowsEmptyReply = receipt.terminalAllowsEmptyReply
            next[index].commandAllowsEmptyReply = receipt.commandAllowsEmptyReply
        } else {
            next.append(record(for: receipt))
        }
        let result = commit(next, to: store)
        guard result.succeeded else { return result }
        acceptedReceipt = nil
        let active = store?.saveActiveRun(nil) ?? .ok
        if !active.succeeded {
            markStorageFailure(active, pauseForRecovery: false)
        }
        return active
    }

    mutating func markDelivered(
        runID: String,
        submissionKey: String?,
        in store: ChatDraftStore?
    ) -> LocalStoreWriteResult {
        guard let index = entries.firstIndex(where: {
            $0.acceptedRunID == runID
                && (submissionKey == nil || $0.submissionKey == submissionKey)
        }), entries[index].markDelivered()
        else { return .failed(.corruptFile) }
        return commit(entries, to: store)
    }

    struct Submission {
        let entries: [ChatQueuedTurn]
        let turn: ChatQueuedTurn
    }

    func preparingExactReplay(
        id: String,
        historyEnd: Int?,
        knownIDs: Set<String>,
        at date: Date = Date()
    ) -> Submission? {
        guard let index = entries.firstIndex(where: { $0.id == id && $0.state == .ambiguous }),
              entries[index].stagedAttachments.isEmpty,
              entries[index].steerRunID == nil,
              entries[index].acceptedRunID == nil
        else { return nil }
        var next = entries
        next[index].historyEnd = historyEnd
        next[index].knownIDs = knownIDs
        guard next[index].resumeExactRequest(at: date.timeIntervalSince1970) else {
            return nil
        }
        return Submission(entries: next, turn: next[index])
    }

    func preparingSubmission(
        id: String,
        historyEnd: Int?,
        knownIDs: Set<String>,
        carriesSubmissionKey: Bool,
        at date: Date = Date()
    ) -> Submission? {
        guard let index = entries.firstIndex(where: { $0.id == id && $0.state == .queued }),
              entries[index].stagedAttachments.isEmpty,
              entries[index].steerRunID == nil
        else { return nil }
        var next = entries
        next[index].historyEnd = historyEnd
        next[index].knownIDs = knownIDs
        let key = next[index].submissionKey ?? RunSubmissionIdentity.make()
        guard next[index].beginSubmission(
            submissionKey: key,
            at: date.timeIntervalSince1970)
        else { return nil }
        return Submission(entries: next, turn: next[index])
    }

    func nextQueuedMessage() -> ChatQueuedTurn? {
        entries
            .filter { $0.state == .queued }
            .sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt < $1.createdAt }
            .first
    }

    func displayMessages(excluding canonical: [ChatMessage]) -> [ChatMessage] {
        let admitted = entries.filter { $0.admittedAt != nil }
        let inFlight = Set(admitted.filter { $0.state != .queued }.map(\.localMessageID))
        let existing = inFlight.isEmpty
            ? Set<String>()
            : Set(canonical.lazy.map(\.id).filter { inFlight.contains($0) })
        var result = admitted.compactMap { entry -> ChatMessage? in
            guard !existing.contains(entry.localMessageID) else { return nil }
            return ChatMessage(
                id: entry.localMessageID,
                role: "user",
                content: entry.stagedAttachments.isEmpty ? entry.text : entry.summary,
                timestamp: entry.admittedAt,
                attachmentPaths: entry.attachments.map(\.path),
                displayKind: entry.origin == .systemPlaceholder ? "outbox_placeholder" : "outbox_message",
                delivery: entry.deliveryState)
        }
        if let receipt = acceptedReceipt,
           let row = acceptedDisplayMessage(receipt, excluding: canonical),
           !canonical.contains(where: { $0.id == row.id }),
           !result.contains(where: { $0.id == row.id })
        {
            result.insert(row, at: 0)
        }
        return result
    }

    func acceptedDisplayMessage(_ receipt: ActiveTurnRecovery, excluding canonical: [ChatMessage]) -> ChatMessage? {
        let matches = canonical.filter { row in
            guard row.role == "user",
                  let index = row.sourceIndex,
                  row.displayKind != "internal_notification",
                  !receipt.knownIDs.contains(row.id),
                  row.content == receipt.text,
                  Set(row.attachmentPaths) == receipt.attachmentPaths
            else { return false }
            if let historyEnd = receipt.historyEnd { return index >= historyEnd }
            guard let submittedAt = receipt.submittedAt,
                  let timestamp = row.timestamp,
                  timestamp.isFinite
            else { return false }
            return timestamp + 2 >= submittedAt
        }
        guard matches.count != 1 else { return nil }
        let localID = receipt.pendingSendID
            ?? receipt.queuedTurnID.map { "local-outbox-" + $0 }
            ?? "accepted-" + receipt.runID
        return ChatMessage(
            id: localID,
            role: "user",
            content: receipt.text,
            timestamp: receipt.submittedAt,
            sourceIndex: nil,
            attachmentPaths: receipt.attachmentPaths.sorted(),
            displayKind: receipt.commandAllowsEmptyReply == true ? "outbox_placeholder" : "outbox_message",
            delivery: .accepted)
    }

    static func persist(_ snapshot: [ChatQueuedTurn], to store: ChatDraftStore?) -> LocalStoreWriteResult {
        guard let encoded = ChatSendQueueCodec.encode(snapshot) else {
            return .failed(.encoding)
        }
        return store?.saveQueued(snapshot.isEmpty ? nil : encoded) ?? .ok
    }

    static func restore(from store: ChatDraftStore?) -> (entries: [ChatQueuedTurn]?, result: LocalStoreWriteResult) {
        guard let store else { return (nil, .ok) }
        let loaded = store.loadQueuedResult()
        guard loaded.result.succeeded else { return (nil, loaded.result) }
        guard let data = loaded.value else { return (nil, .ok) }
        guard let snapshot = ChatSendQueueCodec.decode(data) else {
            return (nil, .failed(.corruptFile))
        }
        return (snapshot, .ok)
    }

    @discardableResult
    mutating func reconcileAttachmentStages(
        sessionID: String,
        to store: ChatDraftStore,
        releasedTurnIDs: Set<String> = []
    ) -> LocalStoreWriteResult {
        staleStageTurnIDs.formUnion(releasedTurnIDs)
        let loaded = store.loadOutboxAttachments()
        guard loaded.result.succeeded else {
            stageInspectionFailed = true
            return loaded.result
        }
        stageInspectionFailed = false
        unresolvedStageFiles = []
        for (fileName, bytes) in loaded.values.sorted(by: { $0.key < $1.key }) {
            guard let stage = try? JSONDecoder().decode(OutboxAttachmentStage.self, from: bytes),
                  store.isOutboxAttachmentFile(fileName, turnID: stage.turnID),
                  (try? stage.validated(sessionID: sessionID)) != nil
            else {
                unresolvedStageFiles.insert(fileName)
                continue
            }
            if let row = entries.first(where: { $0.id == stage.turnID }),
               row.stagedAttachments.map(\.id) == stage.batch.items.map(\.id)
            {
                continue
            }
            let payloads = stage.batch.items.compactMap { item -> ChatAttachmentPayload? in
                guard case .ready(let uploaded) = item.state else { return nil }
                return ChatAttachmentPayload(uploaded: uploaded)
            }
            let fullyUploaded = payloads.count == stage.batch.items.count
            let queueOwns = entries.contains {
                $0.id == stage.turnID && $0.stagedAttachments.isEmpty && $0.attachments == payloads
            }
            let pendingOwns = pendingSend?.queuedTurnID == stage.turnID && pendingSend?.attachments == payloads
            let acceptedOwns = acceptedReceipt?.queuedTurnID == stage.turnID
                && acceptedReceipt?.attachmentPaths == Set(payloads.map(\.path))
            if fullyUploaded && (queueOwns || pendingOwns || acceptedOwns) {
                staleStageTurnIDs.insert(stage.turnID)
            } else if !releasedTurnIDs.contains(stage.turnID) {
                unresolvedStageFiles.insert(fileName)
            }
        }
        var result = LocalStoreWriteResult.ok
        for turnID in staleStageTurnIDs.sorted() {
            let deleted = store.saveOutboxAttachment(turnID: turnID, value: nil)
            if deleted.succeeded {
                staleStageTurnIDs.remove(turnID)
            } else {
                result = deleted
            }
        }
        if !unresolvedStageFiles.isEmpty { return .failed(.corruptFile) }
        attachmentOwnershipUnverified = false
        return result
    }

    mutating func markAttachmentOwnershipUnverified() {
        attachmentOwnershipUnverified = true
    }

    mutating func setStorageDegraded(reason: String, pauseForRecovery: Bool) {
        storageHealth = .degraded(reason: reason)
        if pauseForRecovery { recoveryPaused = true }
    }

    mutating func restoreDurably(
        from store: ChatDraftStore?,
        userPaused: Bool
    ) -> (
        entries: [ChatQueuedTurn]?,
        result: LocalStoreWriteResult,
        pendingUnreadable: Bool,
        acceptedUnreadable: Bool,
        restoredPending: OutboxPendingSend?,
        restoredAccepted: ActiveTurnRecovery?
    ) {
        let queue = Self.restore(from: store)
        var migrated = false
        if let turns = queue.entries {
            restore(turns)
            migrated = turns != entries
        }
        var pendingUnreadable = false
        var acceptedUnreadable = false
        var restoredPending: OutboxPendingSend?

        if let store {
            let pending = store.loadPending()
            if pending.result.succeeded {
                if let data = pending.value {
                    if let record = try? JSONDecoder().decode(OutboxPendingSend.self, from: data) {
                        restoredPending = record
                        if embed(record) { migrated = true }
                        compatibilityPending = nil
                    } else {
                        pendingUnreadable = true
                    }
                }
            } else {
                pendingUnreadable = true
            }

            let accepted = store.loadActiveRun()
            if accepted.result.succeeded {
                if let data = accepted.value {
                    if let record = try? JSONDecoder().decode(ActiveTurnRecovery.self, from: data) {
                        acceptedReceipt = record
                        if embed(record) { migrated = true }
                    } else {
                        acceptedUnreadable = true
                    }
                }
            } else {
                acceptedUnreadable = true
            }
        }

        if acceptedReceipt == nil,
           let sent = entries.filter({ $0.state == .accepted }).min(by: { $0.createdAt < $1.createdAt })
        {
            acceptedReceipt = receipt(for: sent)
        }
        if migrated, let store {
            let result = Self.persist(entries, to: store)
            if !result.succeeded {
                saveFailed = true
                storageHealth = .degraded(reason: result.failure?.rawValue ?? "diskWrite")
            } else {
                let pending = store.savePending(nil)
                let active = store.saveActiveRun(nil)
                if !pending.succeeded || !active.succeeded {
                    saveFailed = true
                    storageHealth = .degraded(
                        reason: (pending.failure ?? active.failure)?.rawValue ?? "legacyRecoveryCleanup")
                }
            }
        }
        self.userPaused = userPaused
        saveFailed = !queue.result.succeeded
        disposition = .none
        recoveryPaused = false
        let restoredEntries: [ChatQueuedTurn]? = queue.entries == nil && entries.isEmpty ? nil : entries
        return (restoredEntries, queue.result, pendingUnreadable, acceptedUnreadable, restoredPending, acceptedReceipt)
    }

    mutating func repairPersistence(in store: ChatDraftStore?) -> (
        pending: LocalStoreWriteResult,
        queue: LocalStoreWriteResult,
        pendingUnreadable: Bool,
        acceptedUnreadable: Bool,
        pendingUnreadableFailure: LocalStoreWriteFailure?,
        acceptedUnreadableFailure: LocalStoreWriteFailure?,
        needsAttention: Bool,
        repairedPendingFailure: LocalStoreWriteFailure?,
        repairedAcceptedFailure: LocalStoreWriteFailure?
    ) {
        let queue = commit(entries, to: store)
        let pending = store?.savePending(nil) ?? .ok
        var pendingUnreadable = false
        var acceptedUnreadable = false
        var pendingFailure: LocalStoreWriteFailure?
        var acceptedFailure: LocalStoreWriteFailure?
        if let store {
            let pendingLoad = store.loadPending()
            pendingUnreadable = !pendingLoad.result.succeeded
            pendingFailure = pendingLoad.result.failure
            let acceptedLoad = store.loadActiveRun()
            acceptedUnreadable = !acceptedLoad.result.succeeded
            acceptedFailure = acceptedLoad.result.failure
        }
        return (
            pending,
            queue,
            pendingUnreadable,
            acceptedUnreadable,
            pendingFailure,
            acceptedFailure,
            storageHealth != .ok || stageCleanupFailed || attachmentOwnershipUnverified,
            pendingUnreadable ? .corruptFile : nil,
            acceptedUnreadable ? .corruptFile : nil)
    }

    mutating func restoreUnreadableRecords(
        from store: ChatDraftStore,
        pendingUnreadable: Bool,
        acceptedUnreadable: Bool,
        queueUnreadable: Bool
    ) -> (
        pendingRestored: Bool,
        acceptedRestored: Bool,
        queueRestored: [ChatQueuedTurn]?,
        pendingStillUnreadable: Bool,
        acceptedStillUnreadable: Bool,
        queueStillUnreadable: Bool
    ) {
        var pendingRestored = false
        var acceptedRestored = false
        var queueRestored: [ChatQueuedTurn]?
        var pendingStillUnreadable = pendingUnreadable
        var acceptedStillUnreadable = acceptedUnreadable
        var queueStillUnreadable = queueUnreadable
        if pendingUnreadable, compatibilityPending == nil {
            let loaded = store.loadPending()
            if loaded.result.succeeded {
                if let data = loaded.value,
                   let record = try? JSONDecoder().decode(OutboxPendingSend.self, from: data)
                {
                    compatibilityPending = record
                    pendingRestored = true
                }
                if loaded.value == nil || pendingRestored { pendingStillUnreadable = false }
            }
        }
        if acceptedUnreadable, acceptedReceipt == nil {
            let loaded = store.loadActiveRun()
            if loaded.result.succeeded {
                if let data = loaded.value,
                   let record = try? JSONDecoder().decode(ActiveTurnRecovery.self, from: data)
                {
                    acceptedReceipt = record
                    acceptedRestored = true
                }
                if loaded.value == nil || acceptedRestored { acceptedStillUnreadable = false }
            }
        }
        if queueUnreadable, entries.isEmpty {
            let loaded = Self.restore(from: store)
            if loaded.result.succeeded {
                if let restored = loaded.entries {
                    restore(restored)
                    queueRestored = restored
                }
                queueStillUnreadable = false
            }
        }
        return (
            pendingRestored,
            acceptedRestored,
            queueRestored,
            pendingStillUnreadable,
            acceptedStillUnreadable,
            queueStillUnreadable)
    }

    mutating func settleUnreadableRecovery(
        pendingUnreadable: Bool,
        acceptedUnreadable: Bool,
        queueUnreadable: Bool
    ) -> (
        isBlocked: Bool,
        hasUncertainTurn: Bool,
        hasPendingSend: Bool,
        hasAcceptedReceipt: Bool
    ) {
        let blocked = pendingUnreadable || acceptedUnreadable || queueUnreadable
        if !blocked { recoveryPaused = false }
        return (
            blocked,
            entries.contains(where: { $0.state == .ambiguous }),
            pendingSend != nil,
            acceptedReceipt != nil)
    }

    mutating func preparePending(_ pending: OutboxPendingSend, in store: ChatDraftStore?) -> LocalStoreWriteResult {
        compatibilityPending = pending
        return .ok
    }

    private mutating func markStorageFailure(_ result: LocalStoreWriteResult, pauseForRecovery: Bool = true) {
        storageHealth = .degraded(reason: result.failure?.rawValue ?? "diskWrite")
        if pauseForRecovery { recoveryPaused = true }
    }

    private func indexOfRecord(for receipt: ActiveTurnRecovery) -> Int? {
        entries.firstIndex { row in
            if let id = receipt.queuedTurnID, row.id == id { return true }
            if let pendingID = receipt.pendingSendID, row.localMessageID == pendingID { return true }
            return row.submissionKey == receipt.submissionKey
        }
    }

    private func receipt(for row: ChatQueuedTurn) -> ActiveTurnRecovery? {
        guard let run = row.acceptedRunID else { return nil }
        return ActiveTurnRecovery(
            runID: run,
            historyEnd: row.historyEnd,
            knownIDs: row.knownIDs,
            text: row.text,
            attachmentPaths: Set(row.attachments.map(\.path)),
            terminalStatus: row.terminalStatus,
            terminalAllowsEmptyReply: row.terminalAllowsEmptyReply,
            commandAllowsEmptyReply: row.commandAllowsEmptyReply,
            pendingSendID: row.localMessageID,
            queuedTurnID: row.id,
            submissionKey: row.submissionKey,
            submittedAt: row.submittedAt)
    }

    private func record(for receipt: ActiveTurnRecovery) -> ChatQueuedTurn {
        let id: String
        if let queuedTurnID = receipt.queuedTurnID {
            id = queuedTurnID
        } else if let pendingID = receipt.pendingSendID, pendingID.hasPrefix("local-outbox-") {
            id = String(pendingID.dropFirst("local-outbox-".count))
        } else {
            id = UUID().uuidString
        }
        var row = ChatQueuedTurn(
            id: id,
            text: receipt.text,
            attachments: receipt.attachmentPaths.sorted().map(ChatAttachmentPayload.init(historyPath:)),
            composerText: receipt.text,
            origin: .userInput,
            automaticAfterStreamID: nil,
            delivery: .accepted,
            historyEnd: receipt.historyEnd,
            knownIDs: receipt.knownIDs,
            submittedAt: receipt.submittedAt,
            submissionKey: receipt.submissionKey ?? RunSubmissionIdentity.make(),
            admittedAt: receipt.submittedAt,
            acceptedRunID: receipt.runID)
        row.terminalStatus = receipt.terminalStatus
        row.terminalAllowsEmptyReply = receipt.terminalAllowsEmptyReply
        row.commandAllowsEmptyReply = receipt.commandAllowsEmptyReply
        return row
    }

    private mutating func embed(_ pending: OutboxPendingSend) -> Bool {
        if let index = entries.firstIndex(where: {
            $0.id == pending.queuedTurnID || $0.localMessageID == pending.id
        }) {
            guard entries[index].state != .accepted,
                  entries[index].state != .delivered else { return false }
            guard entries[index].markAmbiguous() else { return false }
            entries[index].submittedAt = pending.createdAt
            entries[index].submissionKey = pending.submissionKey
            entries[index].historyEnd = pending.historyEnd
            entries[index].knownIDs = pending.knownIDs
            entries[index].admittedAt = entries[index].admittedAt ?? pending.createdAt
            entries[index].admittedReasoningEffort = pending.reasoningEffort
            return true
        }
        let row = ChatQueuedTurn(
            id: pending.queuedTurnID ?? UUID().uuidString,
            text: pending.text,
            attachments: pending.attachments,
            composerText: pending.composerText,
            origin: pending.origin,
            automaticAfterStreamID: nil,
            delivery: .uncertain,
            historyEnd: pending.historyEnd,
            knownIDs: pending.knownIDs,
            submittedAt: pending.createdAt,
            submissionKey: pending.submissionKey,
            admittedAt: pending.createdAt,
            admittedReasoningEffort: pending.reasoningEffort)
        entries.append(row)
        return true
    }

    private mutating func embed(_ receipt: ActiveTurnRecovery) -> Bool {
        if let index = indexOfRecord(for: receipt) {
            guard entries[index].recordAcceptedRun(receipt.runID) else { return false }
            entries[index].submissionKey = entries[index].submissionKey ?? receipt.submissionKey
            entries[index].submittedAt = entries[index].submittedAt ?? receipt.submittedAt
            entries[index].historyEnd = receipt.historyEnd ?? entries[index].historyEnd
            entries[index].knownIDs = receipt.knownIDs
            entries[index].terminalStatus = receipt.terminalStatus
            entries[index].terminalAllowsEmptyReply = receipt.terminalAllowsEmptyReply
            entries[index].commandAllowsEmptyReply = receipt.commandAllowsEmptyReply
            return true
        }
        entries.append(record(for: receipt))
        return true
    }
}

@dynamicMemberLookup
struct OutboxPresentation: Equatable {
    private let source: MessageOutbox

    init(_ outbox: MessageOutbox) {
        source = outbox
    }

    subscript<Value>(dynamicMember keyPath: KeyPath<MessageOutbox, Value>) -> Value {
        source[keyPath: keyPath]
    }

    func displayMessages(excluding canonical: [ChatMessage]) -> [ChatMessage] {
        source.displayMessages(excluding: canonical)
    }
}

extension MessageOutbox {
    enum AttachmentAdmission {
        case staged([OutboxAttachmentReference])
        case invalid
        case writeFailed
    }

    func stageAttachments(
        _ batch: PersistedAttachmentBatch,
        turnID: String,
        sessionID: String,
        to store: ChatDraftStore
    ) -> AttachmentAdmission {
        let stage = OutboxAttachmentStage(turnID: turnID, batch: batch)
        let references = batch.items.map { OutboxAttachmentReference(id: $0.id, name: $0.name) }
        let owned = Set(entries.flatMap { $0.stagedAttachments.map(\.id) })
        guard references.allSatisfy({ !owned.contains($0.id) }),
              (try? stage.validated(sessionID: sessionID)) != nil,
              let encoded = try? JSONEncoder().encode(stage)
        else { return .invalid }
        guard store.saveOutboxAttachment(turnID: turnID, value: encoded).succeeded else {
            return .writeFailed
        }
        return .staged(references)
    }

    @MainActor
    final class AttachmentDelivery {
        enum Result: Equatable {
            case prepared([ChatAttachmentPayload])
            case unavailable
            case draftTransferFailed
            case receiptWriteFailed
            case uploadFailed
            case cancelled
        }

        private struct Receipt {
            let itemID: UUID
            let uploaded: UploadedAttachment
        }

        private var activeUpload: Task<ChatAttachmentPayload, Error>?
        private var cancelled = false
        private var unpersistedReceipts: [String: Receipt] = [:]

        func cancel() {
            cancelled = true
            activeUpload?.cancel()
        }

        func retainReceipts(for entries: [ChatQueuedTurn]) {
            let staged = Set(entries.filter { !$0.stagedAttachments.isEmpty }.map(\.id))
            unpersistedReceipts = unpersistedReceipts.filter { staged.contains($0.key) }
        }

        func prepare(
            _ turn: ChatQueuedTurn,
            in sessionID: String,
            store: ChatDraftStore,
            service: NativeChatService,
            isCurrent: @MainActor () -> Bool,
            onDraftTransferred: @MainActor ([UUID]) -> Void
        ) async -> Result {
            cancelled = false
            guard let stage = loadStage(for: turn, sessionID: sessionID, from: store) else {
                return .unavailable
            }
            guard store.consumeOutboxAttachmentDraft(stage.batch).succeeded else {
                return .draftTransferFailed
            }
            onDraftTransferred(stage.batch.items.map(\.id))
            var prepared = stage
            defer { activeUpload = nil }
            for index in stage.batch.items.indices {
                let item = stage.batch.items[index]
                if case .ready = item.state { continue }
                guard !cancelled, !Task.isCancelled, isCurrent() else { return .cancelled }
                let uploaded: UploadedAttachment
                if let receipt = unpersistedReceipts[turn.id], receipt.itemID == item.id {
                    uploaded = receipt.uploaded
                } else {
                    do {
                        let task = Task {
                            try await service.uploadOutboxAttachment(
                                sessionID: sessionID,
                                name: item.name,
                                mime: item.mime,
                                bytes: item.data)
                        }
                        activeUpload = task
                        let receipt = try await withTaskCancellationHandler {
                            try await task.value
                        } onCancel: {
                            task.cancel()
                        }
                        guard !cancelled, !Task.isCancelled, isCurrent() else { return .cancelled }
                        guard !receipt.path.isEmpty,
                              !receipt.name.isEmpty,
                              !receipt.mime.isEmpty,
                              receipt.size >= 0,
                              receipt.size <= AttachmentMultipart.defaultMaxBytes
                        else { return .uploadFailed }
                        uploaded = UploadedAttachment(
                            name: receipt.name,
                            path: receipt.path,
                            size: receipt.size,
                            mime: receipt.mime,
                            isImage: receipt.isImage)
                    } catch {
                        return cancelled || Task.isCancelled || !isCurrent() || error is CancellationError
                            ? .cancelled : .uploadFailed
                    }
                }
                var items = prepared.batch.items
                items[index] = PersistedAttachmentDraft(
                    id: item.id,
                    name: uploaded.name,
                    mime: uploaded.mime,
                    byteCount: max(item.byteCount, uploaded.size),
                    data: uploaded.size == item.byteCount ? Data() : item.data,
                    state: .ready(uploaded),
                    reuploading: item.reuploading)
                let next = OutboxAttachmentStage(
                    turnID: turn.id,
                    batch: PersistedAttachmentBatch(
                        version: prepared.batch.version,
                        sessionID: sessionID,
                        items: items))
                unpersistedReceipts[turn.id] = Receipt(itemID: item.id, uploaded: uploaded)
                guard (try? next.validated(sessionID: sessionID)) != nil,
                      let encoded = try? JSONEncoder().encode(next),
                      store.saveOutboxAttachment(turnID: turn.id, value: encoded).succeeded
                else { return .receiptWriteFailed }
                unpersistedReceipts.removeValue(forKey: turn.id)
                prepared = next
            }
            guard !cancelled, !Task.isCancelled, isCurrent() else { return .cancelled }
            let payloads = prepared.batch.items.compactMap { item -> ChatAttachmentPayload? in
                guard case .ready(let uploaded) = item.state else { return nil }
                return ChatAttachmentPayload(uploaded: uploaded)
            }
            return payloads.count == prepared.batch.items.count ? .prepared(payloads) : .unavailable
        }

        private func loadStage(
            for turn: ChatQueuedTurn,
            sessionID: String,
            from store: ChatDraftStore
        ) -> OutboxAttachmentStage? {
            let loaded = store.loadOutboxAttachment(turnID: turn.id)
            guard loaded.result.succeeded,
                  let bytes = loaded.value,
                  let stage = try? JSONDecoder().decode(OutboxAttachmentStage.self, from: bytes),
                  stage.turnID == turn.id,
                  stage.batch.items.map(\.id) == turn.stagedAttachments.map(\.id),
                  (try? stage.validated(sessionID: sessionID)) != nil
            else { return nil }
            return stage
        }
    }
}
