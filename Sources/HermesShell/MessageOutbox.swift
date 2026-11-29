import Foundation

/// One local message list and one verified persistence path. The legacy
/// queue codec is deliberately retained here for lossless upgrade; it is
/// not a second independently writable queue.
extension ChatQueuedTurn {
    var localMessageID: String { "local-outbox-" + id }

    /// A new message durably accepted locally but never attempted remotely.
    var isUnsubmittedAdmission: Bool {
        admittedAt != nil && isWaiting && submittedAt == nil && steerRunID == nil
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
    private var cachedRows: [ChatMessage] = []

    mutating func rows(outbox: MessageOutbox, transcript: ChatTranscript) -> [ChatMessage] {
        let structure = transcript.transcriptStructureID
        if let structure, structure == cachedStructure, outbox.entries == cachedEntries {
            return cachedRows
        }
        cachedStructure = structure
        cachedEntries = outbox.entries
        cachedRows = outbox.displayMessages(excluding: transcript.messages)
        return cachedRows
    }
}

struct MessageOutbox: Equatable {
    private(set) var entries: [ChatQueuedTurn] = []
    var disposition: OutboxDeliveryDisposition = .none
    var submissionInFlight = false
    var editingTurnID: String?
    var userPaused = false
    var recoveryPaused = false
    var saveFailed = false
    var clearRefusal: String?
    var storageHealth: OutboxStorageHealth = .ok

    func automaticDispatchPaused(pausePersistenceFailed: Bool) -> Bool {
        userPaused || recoveryPaused || pausePersistenceFailed
    }
    var hasUnresolvedDelivery: Bool {
        disposition.unresolved || storageHealth != .ok
    }

    /// Called only for a restored snapshot or a published model mutation.
    /// Network dispatch remains separate from local message acceptance.
    mutating func adopt(_ snapshot: [ChatQueuedTurn]) {
        entries = snapshot
    }

    func indexOfSteerableTurn(_ id: String) -> Int? {
        entries.firstIndex {
            $0.id == id && $0.isUnsubmittedAdmission && $0.origin == .userInput &&
            $0.attachments.isEmpty && $0.stagedAttachments.isEmpty && !$0.text.isEmpty
        }
    }

    /// Publish the snapshot only after the verified write. The durable queue
    /// drops its stage reference before the bytes become eligible for removal.
    mutating func commit(_ next: [ChatQueuedTurn], to store: ChatDraftStore?) -> LocalStoreWriteResult {
        let result = Self.persist(next, to: store)
        guard result.succeeded else { return result }
        let retained = Set(next.filter { !$0.stagedAttachments.isEmpty }.map(\.id))
        let released = entries.filter { !$0.stagedAttachments.isEmpty && !retained.contains($0.id) }
        entries = next
        for row in released {
            _ = store?.saveOutboxAttachment(turnID: row.id, value: nil)
        }
        return .ok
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
                             carriesSubmissionKey: Bool, reserveOnly: Bool = false,
                             at date: Date = Date()) -> Submission? {
        guard let index = entries.firstIndex(where: { $0.id == id && $0.isWaiting }),
              entries[index].stagedAttachments.isEmpty, entries[index].steerRunID == nil else { return nil }
        var next = entries
        next[index].historyEnd = historyEnd
        next[index].knownIDs = knownIDs
        next[index].submittedAt = date.timeIntervalSince1970
        next[index].submissionKey = carriesSubmissionKey
            ? (next[index].submissionKey ?? RunSubmissionIdentity.make()) : nil
        next[index].delivery = reserveOnly ? .waiting : .submitting
        return Submission(entries: next, turn: next[index])
    }

    /// Display-only overlay, never included in the confirmed history cache
    /// or in Run reconciliation. A canonical in-flight row owns the same ID.
    func displayMessages(excluding canonical: [ChatMessage]) -> [ChatMessage] {
        let admitted = entries.filter { $0.admittedAt != nil }
        guard !admitted.isEmpty else { return [] }
        let inFlight = Set(admitted.filter { !$0.isWaiting }.map(\.localMessageID))
        let existing = inFlight.isEmpty ? Set<String>() :
            Set(canonical.lazy.map(\.id).filter { inFlight.contains($0) })
        return admitted.compactMap { entry in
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
