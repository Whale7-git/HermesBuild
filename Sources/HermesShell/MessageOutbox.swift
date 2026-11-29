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
