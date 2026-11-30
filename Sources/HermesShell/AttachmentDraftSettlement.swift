import Foundation

extension ChatDraftStore {
    func consumeSettledAttachmentPaths(_ paths: Set<String>, sessionID: String) -> LocalStoreWriteResult {
        guard !paths.isEmpty else { return .ok }
        let loaded = loadAttachmentDraft()
        guard loaded.result.succeeded else { return loaded.result }
        guard let data = loaded.value else { return .ok }
        guard let batch = try? JSONDecoder().decode(PersistedAttachmentBatch.self, from: data),
              batch.version == PersistedAttachmentBatch.currentVersion,
              batch.sessionID == sessionID else { return .failed(.corruptFile) }
        let remaining = batch.removingSettledPaths(paths)
        guard remaining != batch else { return .ok }
        if remaining.items.isEmpty { return saveAttachmentDraft(nil) }
        guard let encoded = try? JSONEncoder().encode(remaining) else { return .failed(.encoding) }
        return saveAttachmentDraft(encoded)
    }
}


/// Separate protected attachment batch, bound to its exact Outbox row.
struct OutboxAttachmentStage: Codable, Equatable, Sendable {
    let turnID: String
    var batch: PersistedAttachmentBatch

    func validated(sessionID: String) throws {
        var checked = AttachmentBatch(sessionID: sessionID)
        try checked.restorePersisted(batch)
        guard !batch.items.isEmpty else { throw AttachmentError.invalidMetadata }
    }
}

extension ChatDraftStore {
    func consumeOutboxAttachmentDraft(_ staged: PersistedAttachmentBatch) -> LocalStoreWriteResult {
        let loaded = loadAttachmentDraft()
        guard loaded.result.succeeded else { return loaded.result }
        guard let data = loaded.value else { return .ok }
        guard let current = try? JSONDecoder().decode(PersistedAttachmentBatch.self, from: data),
              current.version == PersistedAttachmentBatch.currentVersion,
              current.sessionID == staged.sessionID else { return .failed(.corruptFile) }
        let ids = Set(staged.items.map(\.id))
        let overlap = current.items.filter { ids.contains($0.id) }
        guard overlap.allSatisfy({ staged.items.contains($0) }) else { return .failed(.corruptFile) }
        guard !overlap.isEmpty else { return .ok }
        let remaining = PersistedAttachmentBatch(version: current.version, sessionID: current.sessionID,
            items: current.items.filter { !ids.contains($0.id) })
        if remaining.items.isEmpty { return saveAttachmentDraft(nil) }
        guard let encoded = try? JSONEncoder().encode(remaining) else { return .failed(.encoding) }
        return saveAttachmentDraft(encoded)
    }
}
