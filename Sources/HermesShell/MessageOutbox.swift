import Foundation

/// One local message list and one verified persistence path. The legacy
/// queue codec is deliberately retained here for lossless upgrade; it is
/// not a second independently writable queue.
extension ChatQueuedTurn {
    var localMessageID: String { "local-outbox-" + id }

    /// A new message durably accepted locally but never attempted remotely.
    var isUnsubmittedAdmission: Bool {
        admission.isAdmitted && isWaiting && submittedAt == nil && steerRunID == nil
    }
}

/// The exact request reserved immediately before a POST may leave the device.
///
/// This belongs to the Outbox rather than to the UI model. `PendingSend` is
/// retained as a model-scoped compatibility alias so existing callers and
/// persisted records keep the same encoded shape.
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
    /// Whether the user typed this message or the client supplied the
    /// attachment-only placeholder. Retry preserves the original decision.
    let origin: ChatSendOrigin
    /// Dismissing the provisional bubble cannot destroy POST evidence.
    /// Optional preserves decoding of durable records created by old builds.
    var hiddenFromTranscript: Bool? = nil
    // Optional for backward compatibility. Text and attachment equality never
    // grants ownership of another queued transaction.
    var queuedTurnID: String? = nil
    /// Optional so old protected records never falsely claim a keyed POST.
    var submissionKey: String? = nil
    var reasoningEffort: String? = nil

    func resolution(in snapshot: ChatSnapshot) -> PendingReconcileResult {
        resolution(in: [snapshot])
    }

    func deliveryEvidence(in pages: [ChatSnapshot]) -> PendingReconcileResult {
        DeliveryReconciliationPolicy.resolve(
            text: text, attachments: attachments, historyEnd: historyEnd,
            knownIDs: knownIDs, pages: pages)
    }

    /// Older FIFO admissions did not save a history boundary. The latest
    /// matching text and reply can help the person identify the old request.
    /// Neither row proves the submission key or grants automatic recovery.
    func replyCandidateForConfirmation(in head: ChatSnapshot) -> ReplyCandidate? {
        guard historyEnd == nil, submissionKey != nil, attachments.isEmpty,
              !head.readOnly, head.activeRunEvidence == .absent else { return nil }
        let rows = head.messages
        let anchor = rows.lastIndex { $0.sourceIndex != nil && knownIDs.contains($0.id) }
        let matching = rows.indices.filter { index in
            let row = rows[index]
            let newer = anchor.map { $0 < index } ??
                (row.timestamp.map { $0.isFinite && $0 >= floor(createdAt) } == true)
            return newer && row.role == "user" && row.sourceIndex != nil &&
                row.displayKind != "internal_notification" && !knownIDs.contains(row.id) &&
                row.attachmentPaths.isEmpty &&
                row.content.trimmingCharacters(in: .whitespacesAndNewlines) == text
        }
        guard matching.count == 1, let index = matching.first,
              let reply = rows.dropFirst(index + 1).prefix(while: { $0.role != "user" }).last,
              reply.role == "assistant", reply.sourceIndex != nil,
              !knownIDs.contains(reply.id), ChatRenderableText.hasVisibleContent(reply.content) else { return nil }
        return ReplyCandidate(user: rows[index], reply: reply)
    }

    func resolution(in pages: [ChatSnapshot]) -> PendingReconcileResult {
        // Without a returned Run ID, an empty local Gateway index cannot prove
        // either absence or execution completion. A matched user row proves
        // delivery, not that the agent has finished.
        guard submissionKey == nil else { return .failed }
        return deliveryEvidence(in: pages)
    }
}

extension OutboxPendingSend {
    /// A queued reservation already persisted the exact request and recovery
    /// boundary. Copy it rather than resampling model state. Restored
    /// in-flight rows are intentionally exposed as `.uncertain`, so all three
    /// nonterminal delivery values are valid sources for this recovery proof.
    init?(queuedTurn: ChatQueuedTurn) {
        guard queuedTurn.delivery == .waiting ||
                queuedTurn.delivery == .submitting ||
                queuedTurn.delivery == .uncertain,
              queuedTurn.steerRunID == nil,
              let createdAt = queuedTurn.submittedAt,
              createdAt.isFinite,
              createdAt > 0,
              queuedTurn.knownIDs.count <= ChatQueuedTurn.maximumKnownIDs else {
            return nil
        }
        // Preserve the identity used by records created before queue admission
        // was persisted. New admissions keep the canonical Outbox row identity.
        let pendingID = queuedTurn.admittedAt == nil
            ? "local-recovered-" + queuedTurn.id
            : queuedTurn.localMessageID
        self.init(
            id: pendingID,
            text: queuedTurn.text,
            attachments: queuedTurn.attachments,
            composerText: queuedTurn.composerText,
            historyEnd: queuedTurn.historyEnd,
            knownIDs: queuedTurn.knownIDs,
            createdAt: createdAt,
            origin: queuedTurn.origin,
            queuedTurnID: queuedTurn.id,
            submissionKey: queuedTurn.submissionKey,
            reasoningEffort: queuedTurn.admittedReasoningEffort)
    }
}

/// Disposition of the exact pending delivery receipt. It does not describe
/// Gateway execution, history loading or composer admission.
enum OutboxDeliveryDisposition: Equatable, Sendable {
    case none, reconciling, awaitingDecision, acceptedUnretired, absent

    var unresolved: Bool {
        switch self {
        case .reconciling, .awaitingDecision, .acceptedUnretired: return true
        case .none, .absent: return false
        }
    }

    var label: String {
        switch self {
        case .none: return "none"
        case .reconciling: return "reconciling"
        case .awaitingDecision: return "awaitingDecision"
        case .acceptedUnretired: return "acceptedUnretired"
        case .absent: return "absent"
        }
    }
}

enum OutboxStorageHealth: Equatable, Sendable {
    case ok
    case degraded(reason: String)
    var label: String { self == .ok ? "ok" : "degraded" }
}

/// Reuse the Outbox display rows while only the text of an existing transcript
/// row changes. Either a new structure token or changed entries invalidates them.
struct OutboxTimelineOverlay {
    private var cachedStructure: UUID?
    private var cachedEntries: [ChatQueuedTurn] = []
    private var cachedAcceptedReceipt: ActiveTurnRecovery?
    private var cachedRows: [ChatMessage] = []

    mutating func rows(outbox: MessageOutbox, transcript: ChatTranscript) -> [ChatMessage] {
        let structure = transcript.transcriptStructureID
        let accepted = outbox.acceptedReceipt
        if let structure, structure == cachedStructure, outbox.entries == cachedEntries,
           accepted == cachedAcceptedReceipt {
            return cachedRows
        }
        cachedStructure = structure
        cachedEntries = outbox.entries
        cachedAcceptedReceipt = accepted
        cachedRows = outbox.displayMessages(excluding: transcript.messages)
        return cachedRows
    }
}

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
        case missing
        case protected
        case invalid
        case conflicting
    }

    private(set) var entries: [ChatQueuedTurn] = []
    var disposition: OutboxDeliveryDisposition = .none
    var submissionInFlight = false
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
    var stageCleanupFailed: Bool {
        stageInspectionFailed || !staleStageTurnIDs.isEmpty || !unresolvedStageFiles.isEmpty
    }
    /// Once an exact uploaded payload is owned by the queue, PendingSend or
    /// accepted receipt, a failed deletion is cleanup debt. Only missing
    /// ownership or an uninspectable stage directory blocks network mutation.
    var stageCleanupBlocksNetworkMutation: Bool {
        stageInspectionFailed || !unresolvedStageFiles.isEmpty
    }

    func automaticDispatchPaused(pausePersistenceFailed: Bool,
                                 deferringRunRecovery: Bool = false) -> Bool {
        userPaused || pausePersistenceFailed || (recoveryPaused && !deferringRunRecovery)
    }
    var hasUnresolvedDelivery: Bool {
        disposition.unresolved
    }
    /// Local record and attachment facts can make another network mutation
    /// unsafe without claiming that the last reply or POST has an unknown
    /// outcome. Keep the two user-facing meanings separate.
    var blocksNetworkMutation: Bool {
        hasUnresolvedDelivery || blocksLocalNetworkMutation
    }
    /// Durable local damage blocks every network mutation. An unresolved
    /// earlier delivery does not: canonical Gateway FIFO can accept a later,
    /// different idempotency key while the exact earlier receipt is retained
    /// and cannot be replayed as a fresh request.
    var blocksLocalNetworkMutation: Bool {
        storageHealth != .ok || attachmentOwnershipUnverified ||
            stageCleanupBlocksNetworkMutation
    }

    /// One local admission proposal owns the durable queue row. The caller
    /// publishes it only after `commit` verifies the complete snapshot write.
    func preparingAdmission(id: String, text: String,
                            attachments: [ChatAttachmentPayload], composerText: String,
                            origin: ChatSendOrigin, activeRunID: String?,
                            historyEnd: Int?, knownIDs: Set<String>,
                            submissionKey: String?, reasoningEffort: String?,
                            steerRunID: String?,
                            stagedAttachments: [OutboxAttachmentReference]) -> Admission? {
        guard entries.count < ChatQueuedTurn.maximumCount,
              !entries.contains(where: { $0.id == id }) else { return nil }
        let turn = ChatQueuedTurn(id: id, text: text, attachments: attachments,
            composerText: composerText, origin: origin,
            automaticAfterStreamID: activeRunID,
            delivery: steerRunID == nil ? .waiting : .submitting,
            historyEnd: historyEnd, knownIDs: knownIDs,
            submissionKey: steerRunID == nil ? submissionKey : nil,
            admittedAt: Date().timeIntervalSince1970,
            admittedReasoningEffort: reasoningEffort,
            steerRunID: steerRunID, stagedAttachments: stagedAttachments)
        return Admission(turn: turn, entries: entries + [turn])
    }
    var storageNeedsAttention: Bool {
        storageHealth != .ok || attachmentOwnershipUnverified || stageCleanupFailed
    }

    /// Publish a decoded snapshot through the Outbox's recovery semantics.
    /// A reservation may precede its PendingSend write, so restored
    /// `.submitting` rows and waiting rows carrying a submitted timestamp are
    /// represented as uncertain and cannot be dispatched automatically.
    mutating func restore(_ snapshot: [ChatQueuedTurn]) {
        entries = ChatQueueOrdering.prioritize(snapshot.map { original in
            var turn = original
            if turn.delivery == .submitting ||
                (turn.delivery == .waiting && turn.submittedAt != nil) {
                turn.delivery = .uncertain
                turn.automaticAfterStreamID = nil
            }
            return turn
        })
    }

    /// A never-submitted admission can remain queued after restore. Any other
    /// unresolved row must pause automatic dispatch until an explicit,
    /// verified recovery action resolves it.
    var requiresRecoveryPauseAfterRestore: Bool {
        entries.contains {
            !$0.isUnsubmittedAdmission && $0.delivery != .accepted
        }
    }

    /// A failed persistence attempt may still leave a possible network mutation
    /// in memory as uncertain. This changes no stored snapshot and cannot grant
    /// a retry or dispatch permission.
    mutating func failClosedAfterPersistenceFailure(id: String) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].delivery = .uncertain
        entries[index].automaticAfterStreamID = nil
    }

    func indexOfSteerableTurn(_ id: String) -> Int? {
        entries.firstIndex {
            $0.id == id && $0.isUnsubmittedAdmission && $0.origin == .userInput &&
            $0.attachments.isEmpty && $0.stagedAttachments.isEmpty && !$0.text.isEmpty
        }
    }

    /// Queue editing and reordering are pure Outbox policy. Callers own only
    /// runtime exclusion and the durable publish of a returned replacement.
    func removingQueuedTurn(id: String) -> QueueMutation {
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            return .rejected(.missing)
        }
        guard entries[index].delivery != .submitting,
              entries[index].delivery != .accepted,
              acceptedReceipt?.queuedTurnID != id else {
            return .rejected(.protected)
        }
        var next = entries
        next.remove(at: index)
        return .replacement(next)
    }

    func editingQueuedTurn(id: String, composerText: String,
                           attachmentOnlyText: String) -> QueueMutation {
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            return .rejected(.missing)
        }
        guard let edited = entries[index].edited(
            composerText: composerText, attachmentOnlyText: attachmentOnlyText) else {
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
        switch entries[index].delivery {
        case .submitting, .accepted:
            return .rejected(.protected)
        case .uncertain:
            return .rejected(.conflicting)
        case .waiting:
            break
        }
        var next = entries
        next[index].text = trimmed
        next[index].composerText = trimmed
        next[index].origin = .userInput
        next[index].delivery = .waiting
        next[index].automaticAfterStreamID = nil
        next[index].historyEnd = nil
        next[index].knownIDs = []
        next[index].submittedAt = nil
        next[index].submissionKey = nil
        return .replacement(next)
    }

    func movingQueuedTurn(id: String, before targetID: String) -> QueueMutation {
        guard id != targetID else { return .rejected(.invalid) }
        guard !entries.contains(where: { $0.delivery == .submitting }) else {
            return .rejected(.protected)
        }
        guard let source = entries.firstIndex(where: {
            $0.id == id && $0.delivery != .accepted
        }) else { return .rejected(.missing) }
        guard let target = entries.firstIndex(where: { $0.id == targetID }) else {
            return .rejected(.missing)
        }
        var next = entries
        let turn = next.remove(at: source)
        let insertion = source < target ? target - 1 : target
        next.insert(turn, at: insertion)
        return .replacement(ChatQueueOrdering.prioritize(next))
    }

    func replacingQueuedTurns(_ turns: [ChatQueuedTurn]) -> QueueMutation {
        guard turns.count <= ChatQueuedTurn.maximumCount,
              Set(turns.map(\.id)).count == turns.count else {
            return .rejected(.invalid)
        }
        // A bulk replacement cannot erase or rewrite an in-flight row. Those
        // rows retain the only durable evidence for a possible POST. Preserve
        // the exact protected row instead of rejecting every operation that
        // also includes unrelated mutable rows.
        var protected = Set(entries.filter {
            $0.delivery == .submitting || $0.delivery == .accepted
        }.map(\.id))
        let receiptOwned = acceptedReceipt?.queuedTurnID.flatMap { id in
            entries.first { $0.id == id }
        }
        if let receiptOwned {
            protected.insert(receiptOwned.id)
            if turns.contains(where: {
                $0.id == receiptOwned.id && $0 != receiptOwned
            }) {
                return .rejected(.conflicting)
            }
        }
        guard protected.isSubset(of: Set(turns.map(\.id))) else {
            return .rejected(.protected)
        }
        let oldSubmitting = entries.filter { $0.delivery == .submitting }
        guard turns.filter({ $0.delivery == .submitting }) == oldSubmitting else {
            return .rejected(.conflicting)
        }
        let oldAccepted = entries.filter { $0.delivery == .accepted }
        guard turns.filter({ $0.delivery == .accepted }) == oldAccepted else {
            return .rejected(.conflicting)
        }
        return .replacement(ChatQueueOrdering.prioritize(turns))
    }

    /// Publish the snapshot only after the verified write. The durable queue
    /// drops its stage reference before the bytes become eligible for removal.
    mutating func commit(_ next: [ChatQueuedTurn], to store: ChatDraftStore?) -> LocalStoreWriteResult {
        let result = Self.persist(next, to: store)
        guard result.succeeded else { return result }
        let previousStages = Set(entries.filter { !$0.stagedAttachments.isEmpty }.map(\.id))
        let nextStages = Set(next.filter { !$0.stagedAttachments.isEmpty }.map(\.id))
        let released = previousStages.subtracting(nextStages)
        entries = next
        guard let store else {
            if !released.isEmpty {
                staleStageTurnIDs.formUnion(released)
            }
            return .ok
        }
        guard store.supportsProtectedOutboxAttachments else { return .ok }
        // Queue identity is already durable and published. A stage-file
        // cleanup failure is a separate degraded fact tracked by
        // MessageOutbox, so it must not tell the caller that admission failed.
        _ = reconcileAttachmentStages(sessionID: store.sessionID, to: store, releasedTurnIDs: released)
        return .ok
    }

    /// Queue entries and delivery receipts share one transactional owner.
    /// Persistence results are reported by the owning model, never duplicated
    /// into a second ledger object.
    var pendingSend: OutboxPendingSend?
    private(set) var pendingSendIsPersisted = false
    var acceptedReceipt: ActiveTurnRecovery?

    mutating func commitPending(_ pending: OutboxPendingSend,
                                in store: ChatDraftStore?) -> LocalStoreWriteResult {
        guard let data = try? JSONEncoder().encode(pending) else { return .failed(.encoding) }
        let result = store?.savePending(data) ?? .ok
        if result.succeeded {
            pendingSend = pending
            pendingSendIsPersisted = true
        }
        return result
    }

    mutating func persistPending(in store: ChatDraftStore?) -> LocalStoreWriteResult {
        guard let pendingSend else { return .ok }
        return commitPending(pendingSend, in: store)
    }

    mutating func restorePending(_ pending: OutboxPendingSend?) {
        pendingSend = pending
        pendingSendIsPersisted = pending != nil
    }

    /// A queued request already has its exact key, payload and boundary in the
    /// queue record. Hold the projection only in memory instead of duplicating
    /// the same transaction in a second file.
    mutating func installPendingInMemory(_ pending: OutboxPendingSend) {
        pendingSend = pending
        pendingSendIsPersisted = false
    }

    mutating func restoreAccepted(_ receipt: ActiveTurnRecovery?) {
        acceptedReceipt = receipt
    }

    mutating func clearPending(expectedID: String, in store: ChatDraftStore?) -> LocalStoreWriteResult {
        guard pendingSend?.id == expectedID else { return .failed(.corruptFile) }
        let result = pendingSendIsPersisted ? (store?.savePending(nil) ?? .ok) : .ok
        if result.succeeded {
            pendingSend = nil
            pendingSendIsPersisted = false
        }
        return result
    }

    func queueOwns(_ pending: OutboxPendingSend) -> Bool {
        guard let id = pending.queuedTurnID,
              let row = entries.first(where: { $0.id == id }) else { return false }
        return (row.delivery == .submitting || row.delivery == .uncertain) &&
            row.submittedAt == pending.createdAt &&
            row.submissionKey == pending.submissionKey &&
            row.text == pending.text &&
            row.attachments == pending.attachments
    }

    mutating func replaceAccepted(_ receipt: ActiveTurnRecovery,
                                  in store: ChatDraftStore?) -> LocalStoreWriteResult {
        guard let data = try? JSONEncoder().encode(receipt) else { return .failed(.encoding) }
        let result = store?.saveActiveRun(data) ?? .ok
        if result.succeeded { acceptedReceipt = receipt }
        return result
    }

    mutating func clearAccepted(expected receipt: ActiveTurnRecovery,
                                in store: ChatDraftStore?) -> LocalStoreWriteResult {
        guard acceptedReceipt == receipt else { return .failed(.corruptFile) }
        let result = store?.saveActiveRun(nil) ?? .ok
        if result.succeeded { acceptedReceipt = nil }
        return result
    }

    func acceptedReceipt(runID: String, historyEnd: Int?, knownIDs: Set<String>,
                         text: String, attachments: [ChatAttachmentPayload],
                         pendingSend: OutboxPendingSend,
                         command: ChatSlashCommand.Match?) -> ActiveTurnRecovery {
        var receipt = ActiveTurnRecovery(
            runID: runID, historyEnd: historyEnd, knownIDs: knownIDs, text: text,
            attachmentPaths: Set(attachments.map(\.path)),
            pendingSendID: pendingSend.id, queuedTurnID: pendingSend.queuedTurnID,
            submissionKey: pendingSend.submissionKey, submittedAt: pendingSend.createdAt)
        if let command, attachments.isEmpty {
            switch command.kind {
            case .compress, .reset: receipt.commandAllowsEmptyReply = true
            case .other: break
            }
        }
        return receipt
    }

    mutating func acknowledgeDelivered(_ pending: OutboxPendingSend,
                                       in store: ChatDraftStore?) -> LocalStoreWriteResult {
        guard let id = pending.queuedTurnID else { return .ok }
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return .ok }
        guard entries[index].needsReconcile,
              entries[index].submissionKey == pending.submissionKey else { return .failed(.corruptFile) }
        var next = entries
        next.remove(at: index)
        return commit(next, to: store)
    }

    /// Commit the queue removal first so a failed write cannot erase the
    /// pre-POST evidence. A surviving accepted receipt makes restart safe.
    mutating func settleAccepted(_ receipt: ActiveTurnRecovery,
                                 in store: ChatDraftStore?) -> (result: LocalStoreWriteResult,
                                                                failedRecord: LocalDataRecord?) {
        guard acceptedReceipt == receipt else { return (.failed(.corruptFile), .activeRun) }
        if let pending = pendingSend, pending.id == receipt.pendingSendID,
           pending.submissionKey != receipt.submissionKey { return (.failed(.corruptFile), .pendingSend) }
        if let id = receipt.queuedTurnID,
           let index = entries.firstIndex(where: { $0.id == id }) {
            let row = entries[index]
            guard row.submissionKey == receipt.submissionKey,
                  row.needsReconcile ||
                    (row.delivery == .accepted && row.acceptedRunID == receipt.runID)
            else { return (.failed(.corruptFile), .queuedTurns) }
            var next = entries
            next.remove(at: index)
            if index == 0, !next.isEmpty, next[0].delivery == .waiting {
                next[0].automaticAfterStreamID = receipt.runID
            }
            let result = commit(next, to: store)
            guard result.succeeded else { return (result, .queuedTurns) }
        }
        if let pending = pendingSend, pending.id == receipt.pendingSendID {
            return (clearPending(expectedID: pending.id, in: store), .pendingSend)
        }
        return (.ok, nil)
    }

    func markingUncertain(id: String) -> [ChatQueuedTurn]? {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        var next = entries
        next[index].delivery = .uncertain
        next[index].automaticAfterStreamID = nil
        return next
    }

    struct Submission {
        let entries: [ChatQueuedTurn]
        let turn: ChatQueuedTurn
    }

    /// Both the foreground sender and the server FIFO use the same immutable,
    /// durably recorded pre-POST boundary and submission identity. Keep the
    /// reservation distinct from `.submitting`: PendingSend must be durable
    /// before the row says that a network request may have left the device.
    func preparingSubmission(id: String, historyEnd: Int?, knownIDs: Set<String>,
                             carriesSubmissionKey: Bool,
                             at date: Date = Date()) -> Submission? {
        guard let index = entries.firstIndex(where: { $0.id == id && $0.isUnsubmittedAdmission }),
              entries[index].stagedAttachments.isEmpty, entries[index].steerRunID == nil else { return nil }
        var next = entries
        next[index].historyEnd = historyEnd
        next[index].knownIDs = knownIDs
        next[index].submittedAt = date.timeIntervalSince1970
        next[index].submissionKey = carriesSubmissionKey
            ? (next[index].submissionKey ?? RunSubmissionIdentity.make()) : nil
        next[index].delivery = .submitting
        return Submission(entries: next, turn: next[index])
    }

    /// Display-only overlay, never included in the confirmed history cache
    /// or in Run reconciliation. A canonical in-flight row owns the same ID.
    func displayMessages(excluding canonical: [ChatMessage]) -> [ChatMessage] {
        let admitted = entries.filter { $0.admittedAt != nil }
        let inFlight = Set(admitted.filter { !$0.isWaiting }.map(\.localMessageID))
        let existing = inFlight.isEmpty ? Set<String>() :
            Set(canonical.lazy.map(\.id).filter { inFlight.contains($0) })
        var result = admitted.compactMap { entry -> ChatMessage? in
            guard !existing.contains(entry.localMessageID) else { return nil }
            let delivery: ChatDeliveryState
            switch entry.delivery {
            case .waiting: delivery = .queued
            case .submitting: delivery = .submitting
            case .uncertain: delivery = .outboxUncertain
            case .accepted: delivery = .accepted
            }
            return ChatMessage(id: entry.localMessageID, role: "user",
                content: entry.stagedAttachments.isEmpty ? entry.text : entry.summary, timestamp: entry.admittedAt,
                attachmentPaths: entry.attachments.map(\.path),
                displayKind: entry.origin == .systemPlaceholder ? "outbox_placeholder" : "outbox_message",
                delivery: delivery)
        }
        if let receipt = acceptedReceipt,
           let row = acceptedDisplayMessage(receipt, excluding: canonical),
           !canonical.contains(where: { $0.id == row.id }),
           !result.contains(where: { $0.id == row.id }) {
            // The accepted Run is at most one turn ahead of the remaining
            // queue. Put its fallback row before followers that have not been
            // admitted yet.
            result.insert(row, at: 0)
        }
        return result
    }

    /// An accepted receipt remains the display owner until exactly one
    /// canonical user row proves the same turn. Matching only text is unsafe:
    /// the pre-POST boundary, known IDs, attachments and Run identity must all
    /// still agree.
    func acceptedDisplayMessage(_ receipt: ActiveTurnRecovery,
                                excluding canonical: [ChatMessage]) -> ChatMessage? {
        let matches = canonical.filter { row in
            guard row.role == "user", let index = row.sourceIndex,
                  row.displayKind != "internal_notification",
                  !receipt.knownIDs.contains(row.id),
                  row.content == receipt.text,
                  Set(row.attachmentPaths) == receipt.attachmentPaths else { return false }
            if let historyEnd = receipt.historyEnd {
                return index >= historyEnd
            }
            // FIFO receipts have no pre-POST content boundary. A timestamp is
            // weaker than an index, so require it to be present and no earlier
            // than the reserved submission time. Otherwise keep the local
            // accepted row rather than hiding it against an older identical
            // message.
            guard let submittedAt = receipt.submittedAt,
                  let timestamp = row.timestamp, timestamp.isFinite else { return false }
            return timestamp + 2 >= submittedAt
        }
        guard matches.count != 1 else { return nil }
        let localID = receipt.pendingSendID ?? receipt.queuedTurnID.map { "local-outbox-" + $0 }
            ?? "accepted-" + receipt.runID
        return ChatMessage(id: localID, role: "user", content: receipt.text,
            timestamp: receipt.submittedAt, sourceIndex: nil,
            attachmentPaths: receipt.attachmentPaths.sorted(),
            displayKind: receipt.commandAllowsEmptyReply == true
                ? "outbox_placeholder" : "outbox_message",
            delivery: .accepted)
    }

    static func persist(_ snapshot: [ChatQueuedTurn],
                        to store: ChatDraftStore?) -> LocalStoreWriteResult {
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

    /// Reconstruct cleanup ownership from the complete durable state. A stage
    /// still referenced by its queue row is live. Once its exact uploaded
    /// payload is in the queue, PendingSend or accepted receipt, its bytes are
    /// redundant and may be removed. Anything else remains untouched.
    @discardableResult
    mutating func reconcileAttachmentStages(sessionID: String, to store: ChatDraftStore,
                                            releasedTurnIDs: Set<String> = []) -> LocalStoreWriteResult {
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
                  (try? stage.validated(sessionID: sessionID)) != nil else {
                unresolvedStageFiles.insert(fileName)
                continue
            }
            if let row = entries.first(where: { $0.id == stage.turnID }),
               row.stagedAttachments.map(\.id) == stage.batch.items.map(\.id) {
                continue
            }
            let payloads = stage.batch.items.compactMap { item -> ChatAttachmentPayload? in
                guard case .ready(let uploaded) = item.state else { return nil }
                return ChatAttachmentPayload(uploaded: uploaded)
            }
            let fullyUploaded = payloads.count == stage.batch.items.count
            let queueOwnsPayload = entries.contains {
                $0.id == stage.turnID && $0.stagedAttachments.isEmpty && $0.attachments == payloads
            }
            let pendingOwnsPayload = pendingSend?.queuedTurnID == stage.turnID &&
                pendingSend?.attachments == payloads
            let acceptedOwnsPayload = acceptedReceipt?.queuedTurnID == stage.turnID &&
                acceptedReceipt?.attachmentPaths == Set(payloads.map(\.path))
            if fullyUploaded && (queueOwnsPayload || pendingOwnsPayload || acceptedOwnsPayload) {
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
        if !unresolvedStageFiles.isEmpty {
            return .failed(.corruptFile)
        }
        attachmentOwnershipUnverified = false
        return result
    }

    /// Unreadable recovery records prevent attachment ownership from being
    /// proven, so network mutations remain degraded until a later successful
    /// read reconciles the actual stage files. Never invent a stage filename:
    /// the synthetic entry has no filesystem owner and can permanently block
    /// sending after the user explicitly abandons the damaged record.
    mutating func markAttachmentOwnershipUnverified() {
        attachmentOwnershipUnverified = true
    }
}


extension MessageOutbox {
    enum AttachmentAdmission {
        case staged([OutboxAttachmentReference])
        case invalid
        case writeFailed
    }

    /// Stage bytes before the queue commits its matching references. Staging
    /// never consumes the composer draft or exposes an admitted queue row.
    func stageAttachments(_ batch: PersistedAttachmentBatch, turnID: String,
                          sessionID: String, to store: ChatDraftStore) -> AttachmentAdmission {
        let stage = OutboxAttachmentStage(turnID: turnID, batch: batch)
        let references = batch.items.map { OutboxAttachmentReference(id: $0.id, name: $0.name) }
        let owned = Set(entries.flatMap { $0.stagedAttachments.map(\.id) })
        guard references.allSatisfy({ !owned.contains($0.id) }),
              (try? stage.validated(sessionID: sessionID)) != nil,
              let encoded = try? JSONEncoder().encode(stage) else { return .invalid }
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
        // A failed local write must not make the next attempt upload a file
        // whose successful response is still available in this runtime.
        private var unpersistedReceipts: [String: Receipt] = [:]

        func cancel() {
            cancelled = true
            activeUpload?.cancel()
        }

        func retainReceipts(for entries: [ChatQueuedTurn]) {
            let staged = Set(entries.filter { !$0.stagedAttachments.isEmpty }.map(\.id))
            unpersistedReceipts = unpersistedReceipts.filter { staged.contains($0.key) }
        }

        func prepare(_ turn: ChatQueuedTurn, in sessionID: String,
                     store: ChatDraftStore, service: NativeChatService,
                     isCurrent: @MainActor () -> Bool,
                     onDraftTransferred: @MainActor ([UUID]) -> Void) async -> Result {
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
                            try await service.uploadOutboxAttachment(sessionID: sessionID,
                                name: item.name, mime: item.mime, bytes: item.data)
                        }
                        activeUpload = task
                        let receipt = try await withTaskCancellationHandler {
                            try await task.value
                        } onCancel: { task.cancel() }
                        guard !cancelled, !Task.isCancelled, isCurrent() else { return .cancelled }
                        guard !receipt.path.isEmpty, !receipt.name.isEmpty, !receipt.mime.isEmpty,
                              receipt.size >= 0, receipt.size <= AttachmentMultipart.defaultMaxBytes
                        else { return .uploadFailed }
                        uploaded = UploadedAttachment(name: receipt.name, path: receipt.path,
                            size: receipt.size, mime: receipt.mime, isImage: receipt.isImage)
                    } catch {
                        return cancelled || Task.isCancelled || !isCurrent() || error is CancellationError
                            ? .cancelled : .uploadFailed
                    }
                }
                var items = prepared.batch.items
                items[index] = PersistedAttachmentDraft(id: item.id, name: uploaded.name, mime: uploaded.mime,
                    byteCount: max(item.byteCount, uploaded.size),
                    data: uploaded.size == item.byteCount ? Data() : item.data, state: .ready(uploaded),
                    reuploading: item.reuploading)
                let next = OutboxAttachmentStage(turnID: turn.id, batch: PersistedAttachmentBatch(
                    version: prepared.batch.version, sessionID: sessionID, items: items))
                unpersistedReceipts[turn.id] = Receipt(itemID: item.id, uploaded: uploaded)
                guard (try? next.validated(sessionID: sessionID)) != nil,
                      let encoded = try? JSONEncoder().encode(next),
                      store.saveOutboxAttachment(turnID: turn.id, value: encoded).succeeded else {
                    return .receiptWriteFailed
                }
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

        private func loadStage(for turn: ChatQueuedTurn, sessionID: String,
                               from store: ChatDraftStore) -> OutboxAttachmentStage? {
            let loaded = store.loadOutboxAttachment(turnID: turn.id)
            guard loaded.result.succeeded, let bytes = loaded.value,
                  let stage = try? JSONDecoder().decode(OutboxAttachmentStage.self, from: bytes),
                  stage.turnID == turn.id,
                  stage.batch.items.map(\.id) == turn.stagedAttachments.map(\.id),
                  (try? stage.validated(sessionID: sessionID)) != nil else { return nil }
            return stage
        }
    }
}
