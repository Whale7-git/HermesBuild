import Foundation

/// One local message list and one verified persistence path. The legacy
/// queue codec is deliberately retained here for lossless upgrade; it is
/// not a second independently writable queue.
struct MessageOutbox {
    private(set) var entries: [ChatQueuedTurn] = []

    /// Called only for a restored snapshot or a published model mutation.
    /// Network dispatch remains separate from local message acceptance.
    mutating func adopt(_ snapshot: [ChatQueuedTurn]) {
        entries = snapshot
    }

    static func persist(_ snapshot: [ChatQueuedTurn],
                        to store: ChatDraftStore?) -> LocalStoreWriteResult {
        guard Set(snapshot.map(\.id)).count == snapshot.count,
              let encoded = ChatSendQueueCodec.encode(snapshot) else {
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
