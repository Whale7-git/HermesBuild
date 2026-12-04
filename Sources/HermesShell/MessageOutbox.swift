import Foundation

extension ChatQueuedTurn {
    var localMessageID: String { "local-outbox-" + id }

    var isUnsubmittedAdmission: Bool {
        admission.isAdmitted && isWaiting && submittedAt == nil && steerRunID == nil
    }
}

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
            text: text, attachments: attachments, historyEnd: historyEnd,
            knownIDs: knownIDs, pages: pages)
    }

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
        guard submissionKey == nil else { return .failed }
        return deliveryEvidence(in: pages)
    }
}

extension OutboxPendingSend {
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

struct OutboxTimelineOverlay {
    private var cachedStructure: UUID?
    private var cachedEntries: [ChatQueuedTurn] = []
    private var cachedAcceptedReceipt: ActiveTurnRecovery?
    private var cachedRows: [ChatMessage] = []

    mutating func rows(outbox: OutboxPresentation, transcript: ChatTranscript) -> [ChatMessage] {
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

    mutating func rows(outbox: MessageOutbox, transcript: ChatTranscript) -> [ChatMessage] {
        rows(outbox: OutboxPresentation(outbox), transcript: transcript)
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
    var blocksNetworkMutation: Bool {
        hasUnresolvedDelivery || blocksLocalNetworkMutation
    }
    var blocksLocalNetworkMutation: Bool {
        storageHealth != .ok || attachmentOwnershipUnverified ||
            stageCleanupBlocksNetworkMutation
    }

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

    var requiresRecoveryPauseAfterRestore: Bool {
        entries.contains {
            !$0.isUnsubmittedAdmission && $0.delivery != .accepted
        }
    }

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
        _ = reconcileAttachmentStages(sessionID: store.sessionID, to: store, releasedTurnIDs: released)
        return .ok
    }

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
                content: entry.stagedAttachments.isEmpty ? entry.text : entry.summary,
                timestamp: entry.admittedAt,
                attachmentPaths: entry.attachments.map(\.path),
                displayKind: entry.origin == .systemPlaceholder
                    ? "outbox_placeholder" : "outbox_message",
                delivery: delivery)
        }
        if let receipt = acceptedReceipt,
           let row = acceptedDisplayMessage(receipt, excluding: canonical),
           !canonical.contains(where: { $0.id == row.id }),
           !result.contains(where: { $0.id == row.id }) {
            result.insert(row, at: 0)
        }
        return result
    }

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
        if let turns = queue.entries {
            restore(turns)
        }

        var pendingUnreadable = false
        var acceptedUnreadable = false
        var restoredPending: OutboxPendingSend?
        var restoredAccepted: ActiveTurnRecovery?
        let queueResult = queue.result
        if let store {
            let pending = store.loadPending()
            if pending.result.succeeded {
                if let data = pending.value {
                    if let record = try? JSONDecoder().decode(OutboxPendingSend.self, from: data) {
                        restorePending(record)
                        restoredPending = record
                    } else {
                        pendingUnreadable = true
                    }
                }
            } else {
                pendingUnreadable = true
            }

        }
        if let store {
            let accepted = store.loadActiveRun()
            if accepted.result.succeeded {
                if let data = accepted.value {
                    if let record = try? JSONDecoder().decode(ActiveTurnRecovery.self, from: data) {
                        restoreAccepted(record)
                        restoredAccepted = record
                    } else {
                        acceptedUnreadable = true
                    }
                }
            } else {
                acceptedUnreadable = true
            }
        }

        self.userPaused = userPaused
        saveFailed = queue.result.succeeded ? false : true
        if pendingUnreadable || acceptedUnreadable || restoredPending != nil || restoredAccepted != nil {
            disposition = .awaitingDecision
        }
        if requiresRecoveryPauseAfterRestore || pendingUnreadable || acceptedUnreadable ||
            restoredPending != nil || restoredAccepted != nil {
            recoveryPaused = true
        }
        if pendingUnreadable || acceptedUnreadable {
            storageHealth = .degraded(reason: LocalStoreWriteFailure.corruptFile.rawValue)
        }
        return (queue.entries, queueResult, pendingUnreadable, acceptedUnreadable,
                restoredPending, restoredAccepted)
    }

    mutating func repairPersistence(
        in store: ChatDraftStore?
    ) -> (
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
        let pending = persistPending(in: store)
        if !pending.succeeded {
            return (pending, .ok, false, false, nil, nil, false, nil, nil)
        }
        let queue = commitWithStore(entries, to: store)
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
        if pendingUnreadable {
            disposition = .awaitingDecision
            recoveryPaused = true
        }
        if acceptedUnreadable { recoveryPaused = true }
        return (pending, queue, pendingUnreadable, acceptedUnreadable,
                pendingFailure, acceptedFailure,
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
        if pendingUnreadable, pendingSend == nil {
            let result = store.loadPending()
            if result.result.succeeded {
                if let data = result.value,
                   let record = try? JSONDecoder().decode(OutboxPendingSend.self, from: data) {
                    restorePending(record)
                    pendingRestored = true
                }
                if result.value == nil || pendingRestored {
                    pendingStillUnreadable = false
                }
            }
        }
        if acceptedUnreadable, acceptedReceipt == nil {
            let result = store.loadActiveRun()
            if result.result.succeeded {
                if let data = result.value,
                   let record = try? JSONDecoder().decode(ActiveTurnRecovery.self, from: data) {
                    restoreAccepted(record)
                    acceptedRestored = true
                }
                if result.value == nil || acceptedRestored {
                    acceptedStillUnreadable = false
                }
            }
        }
        if queueUnreadable, entries.isEmpty {
            let result = Self.restore(from: store)
            if result.result.succeeded {
                if let restored = result.entries {
                    restore(restored)
                    queueRestored = restored
                }
                queueStillUnreadable = false
            }
        }
        return (pendingRestored, acceptedRestored, queueRestored,
                pendingStillUnreadable, acceptedStillUnreadable, queueStillUnreadable)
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
        let restoredUncertain = entries.contains {
            $0.delivery == .uncertain && $0.steerRunID == nil
        }
        if pendingUnreadable || pendingSend != nil || restoredUncertain {
            disposition = .awaitingDecision
        }
        if pendingUnreadable || acceptedUnreadable || queueUnreadable ||
            pendingSend != nil || acceptedReceipt != nil {
            recoveryPaused = true
        }
        return (pendingUnreadable || acceptedUnreadable || queueUnreadable,
                restoredUncertain, pendingSend != nil, acceptedReceipt != nil)
    }

    mutating func commitWithStore(
        _ next: [ChatQueuedTurn],
        to store: ChatDraftStore?
    ) -> LocalStoreWriteResult {
        let result = commit(next, to: store)
        saveFailed = !result.succeeded
        if !result.succeeded {
            storageHealth = .degraded(reason: result.failure?.rawValue ?? "diskWrite")
            recoveryPaused = true
        }
        return result
    }

    mutating func preparePending(
        _ pending: OutboxPendingSend,
        in store: ChatDraftStore?
    ) -> LocalStoreWriteResult {
        installPendingInMemory(pending)
        guard !queueOwns(pending) else { return .ok }
        return persistPending(in: store)
    }

    mutating func clearPendingWithStore(
        expectedID: String,
        in store: ChatDraftStore?
    ) -> LocalStoreWriteResult {
        let result = clearPending(expectedID: expectedID, in: store)
        if !result.succeeded {
            storageHealth = .degraded(reason: result.failure?.rawValue ?? "diskWrite")
            recoveryPaused = true
        }
        return result
    }

    mutating func replaceAcceptedWithStore(
        _ receipt: ActiveTurnRecovery,
        in store: ChatDraftStore?
    ) -> LocalStoreWriteResult {
        replaceAccepted(receipt, in: store)
    }

    mutating func clearAcceptedWithStore(
        expected receipt: ActiveTurnRecovery,
        in store: ChatDraftStore?
    ) -> LocalStoreWriteResult {
        let result = clearAccepted(expected: receipt, in: store)
        if !result.succeeded {
            storageHealth = .degraded(reason: result.failure?.rawValue ?? "diskWrite")
        }
        return result
    }

    mutating func acknowledgeDeliveredWithStore(
        _ pending: OutboxPendingSend,
        in store: ChatDraftStore?
    ) -> LocalStoreWriteResult {
        let result = acknowledgeDelivered(pending, in: store)
        if !result.succeeded {
            storageHealth = .degraded(reason: result.failure?.rawValue ?? "diskWrite")
            recoveryPaused = true
        }
        return result
    }
}

@dynamicMemberLookup
struct OutboxPresentation: Equatable {
    private let source: MessageOutbox

    init(_ outbox: MessageOutbox) { source = outbox }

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
