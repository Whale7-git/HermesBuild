import Foundation

struct ChatDraftStore {
    private let defaults: UserDefaults
    private let fileStore: LocalDataFileStore?
    private let key: String
    let sessionID: String
    var supportsProtectedOutboxAttachments: Bool { fileStore != nil }
    static func legacyBaseURL(instanceID: String) -> String? {
        guard let data = Data(base64Encoded: instanceID),
              let tuple = try? JSONDecoder().decode([String].self, from: data),
              tuple.count == 2, UUID(uuidString: tuple[0]) != nil else { return nil }
        return tuple[1]
    }

    private let legacyKey: String?

    init(instanceID: String, sessionID: String, defaults: UserDefaults = .standard) {
        self.init(instanceID: instanceID, accountScope: nil, sessionID: sessionID,
                  legacyBaseURL: nil, defaults: defaults, fileStore: nil)
    }

    init(instanceID: String, accountScope: String, sessionID: String,
         legacyBaseURL: String? = nil, defaults: UserDefaults = .standard) {
        self.init(instanceID: instanceID, accountScope: accountScope, sessionID: sessionID,
                  legacyBaseURL: legacyBaseURL, defaults: defaults, fileStore: nil)
    }

    init(instanceID: String, accountScope: String, sessionID: String,
         legacyBaseURL: String? = nil, defaults: UserDefaults = .standard,
         fileStore: LocalDataFileStore) {
        self.init(instanceID: instanceID, accountScope: accountScope, sessionID: sessionID,
                  legacyBaseURL: legacyBaseURL, defaults: defaults, fileStore: fileStore)
    }

    private init(instanceID: String, accountScope: String?, sessionID: String,
                 legacyBaseURL: String?, defaults: UserDefaults,
                 fileStore: LocalDataFileStore?) {
        self.defaults = defaults
        self.fileStore = fileStore
        self.sessionID = sessionID
        if let accountScope {
            self.key = ScopedKey.chatDraft(scope: StorageScope(
                instanceID: instanceID, accountScope: accountScope, sessionID: sessionID))
            let legacy = Self.legacyBaseURL(instanceID: instanceID) ?? legacyBaseURL
            self.legacyKey = legacy.map {
                ScopedKey.legacyChatDraft(instanceID: $0, sessionID: sessionID)
            }
        } else {
            self.key = ScopedKey.legacyChatDraft(instanceID: instanceID, sessionID: sessionID)
            self.legacyKey = nil
        }
    }

    private func loadBlob(
        suffix: String,
        file: (LocalDataFileStore) -> (value: Data?, result: LocalStoreWriteResult)
    ) -> (value: Data?, result: LocalStoreWriteResult) {
        if let fileStore { return file(fileStore) }
        return (defaults.data(forKey: key + suffix), .ok)
    }

    private func saveBlob(
        _ value: Data?,
        suffix: String,
        maxBytes: Int? = nil,
        file: (LocalDataFileStore) -> LocalStoreWriteResult
    ) -> LocalStoreWriteResult {
        if let fileStore { return file(fileStore) }
        guard maxBytes.map({ (value?.count ?? 0) <= $0 }) ?? true else {
            return .failed(.payloadTooLarge)
        }
        if let value { defaults.set(value, forKey: key + suffix) }
        else { defaults.removeObject(forKey: key + suffix) }
        return defaults.data(forKey: key + suffix) == value ? .ok : .failed(.diskWrite)
    }

    func loadPending() -> (value: Data?, result: LocalStoreWriteResult) {
        loadBlob(suffix: ".pending") { $0.loadPending() }
    }

    @discardableResult
    func savePending(_ value: Data?) -> LocalStoreWriteResult {
        saveBlob(value, suffix: ".pending") { $0.savePending(value) }
    }

    func loadActiveRun() -> (value: Data?, result: LocalStoreWriteResult) {
        loadBlob(suffix: ".activeRun") { $0.loadActiveRun() }
    }

    @discardableResult
    func saveActiveRun(_ value: Data?) -> LocalStoreWriteResult {
        saveBlob(value, suffix: ".activeRun") { $0.saveActiveRun(value) }
    }

    func loadRunOutcome() -> (value: Data?, result: LocalStoreWriteResult) {
        loadBlob(suffix: ".outcome") { $0.loadRunOutcome() }
    }

    @discardableResult
    func saveRunOutcome(_ value: Data?) -> LocalStoreWriteResult {
        saveBlob(value, suffix: ".outcome") { $0.saveRunOutcome(value) }
    }

    func loadCheckpoint() -> (value: Data?, result: LocalStoreWriteResult) {
        loadBlob(suffix: ".checkpoint") { $0.loadCheckpoint() }
    }

    @discardableResult
    func saveCheckpoint(_ value: Data?) -> LocalStoreWriteResult {
        saveBlob(value, suffix: ".checkpoint",
                 maxBytes: LocalDataFileStore.maxCheckpointBytes) {
            $0.saveCheckpoint(value)
        }
    }

    func loadRunArchives() -> (value: [StoredRunArchive], result: LocalStoreWriteResult) {
        if let fileStore { return fileStore.loadRunArchives() }
        guard let bytes = defaults.data(forKey: key + ".runArchives") else { return ([], .ok) }
        guard let records = try? JSONDecoder().decode([StoredRunArchive].self, from: bytes),
              Set(records.map(\.runID)).count == records.count,
              records.allSatisfy({ !$0.runID.isEmpty && !$0.payload.isEmpty }) else {
            return ([], .failed(.corruptFile))
        }
        return (records, .ok)
    }

    @discardableResult
    func saveRunArchive(_ record: StoredRunArchive) -> LocalStoreWriteResult {
        if let fileStore { return fileStore.saveRunArchive(record) }
        let loaded = loadRunArchives()
        guard loaded.result.succeeded else { return loaded.result }
        guard !record.runID.isEmpty, !record.payload.isEmpty,
              let single = try? JSONEncoder().encode(record) else { return .failed(.encoding) }
        guard single.count <= LocalDataFileStore.maxRunArchiveBytes else { return .failed(.payloadTooLarge) }
        if let old = loaded.value.first(where: { $0.runID == record.runID }) {
            return old == record ? .ok : .failed(.corruptFile)
        }
        guard let bytes = try? JSONEncoder().encode(loaded.value + [record]) else { return .failed(.encoding) }
        defaults.set(bytes, forKey: key + ".runArchives")
        return defaults.data(forKey: key + ".runArchives") == bytes ? .ok : .failed(.diskWrite)
    }

    @discardableResult
    func removeRunArchive(runID: String) -> LocalStoreWriteResult {
        if let fileStore { return fileStore.removeRunArchive(runID: runID) }
        guard !runID.isEmpty else { return .failed(.encoding) }
        let loaded = loadRunArchives()
        guard loaded.result.succeeded else { return loaded.result }
        let records = loaded.value.filter { $0.runID != runID }
        guard let bytes = try? JSONEncoder().encode(records) else { return .failed(.encoding) }
        defaults.set(bytes, forKey: key + ".runArchives")
        return defaults.data(forKey: key + ".runArchives") == bytes ? .ok : .failed(.diskWrite)
    }

    func loadOutboxAttachment(turnID: String) -> (value: Data?, result: LocalStoreWriteResult) {
        guard let fileStore else { return (nil, .failed(.diskWrite)) }
        return fileStore.loadOutboxAttachment(turnID: turnID)
    }

    func loadOutboxAttachments() -> (values: [String: Data], result: LocalStoreWriteResult) {
        guard let fileStore else { return ([:], .failed(.diskWrite)) }
        return fileStore.loadOutboxAttachments()
    }

    func isOutboxAttachmentFile(_ fileName: String, turnID: String) -> Bool {
        fileStore?.isOutboxAttachmentFile(fileName, turnID: turnID) == true
    }

    @discardableResult
    func saveOutboxAttachment(turnID: String, value: Data?) -> LocalStoreWriteResult {
        guard let fileStore else { return .failed(.diskWrite) }
        return fileStore.saveOutboxAttachment(turnID: turnID, value: value)
    }

    func loadAttachmentDraft() -> (value: Data?, result: LocalStoreWriteResult) {
        loadBlob(suffix: ".attachments") { $0.loadAttachmentDraft() }
    }

    @discardableResult
    func saveAttachmentDraft(_ value: Data?) -> LocalStoreWriteResult {
        saveBlob(value, suffix: ".attachments") { $0.saveAttachmentDraft(value) }
    }

    func load() -> String { loadDraftResult().value }

    func loadDraftResult() -> (value: String, result: LocalStoreWriteResult) {
        guard let fileStore else {
            return (defaults.string(forKey: key) ?? "", .ok)
        }
        let loaded = fileStore.loadDraft()
        if let value = loaded.value { return (value, loaded.result) }
        return migrateDraftIfAvailable(loaded)
    }

    @discardableResult
    func save(_ value: String) -> LocalStoreWriteResult {
        guard let fileStore else {
            if let legacy = legacyKey { defaults.removeObject(forKey: legacy) }
            if value.isEmpty { defaults.removeObject(forKey: key) }
            else { defaults.set(value, forKey: key) }
            return .ok
        }
        let result = value.isEmpty ? fileStore.removeDraft() : fileStore.saveDraft(value)
        guard result.succeeded else { return result }
        if let legacy = legacyKey { defaults.removeObject(forKey: legacy) }
        defaults.removeObject(forKey: key)
        return result
    }

    func validateStoredData() -> LocalStoreWriteResult {
        guard fileStore != nil else { return .ok }
        let draft = loadDraftResult()
        if !draft.result.succeeded { return draft.result }
        let queue = loadQueuedResult()
        if !queue.result.succeeded { return queue.result }
        let pending = loadPending().result
        if !pending.succeeded { return pending }
        let active = loadActiveRun().result
        guard active.succeeded else { return active }
        let attachments = loadAttachmentDraft().result
        return attachments.succeeded ? loadRunArchives().result : attachments
    }

    func attachmentDraftFits(_ value: Data?) -> Bool {
        guard let value else { return true }
        guard let encoded = try? JSONEncoder().encode(value) else { return false }
        return encoded.count <= 47 * 1024 * 1024
    }

    func loadQueued() -> Data? { loadQueuedResult().value }

    func loadQueuedResult() -> (value: Data?, result: LocalStoreWriteResult) {
        guard let fileStore else {
            return (defaults.data(forKey: key + Self.queuedSuffix), .ok)
        }
        let loaded = fileStore.loadQueue()
        if let value = loaded.value { return (value, loaded.result) }
        return migrateQueueIfAvailable(loaded)
    }

    func retryMigration() -> (draft: LocalStoreWriteResult, queue: LocalStoreWriteResult) {
        guard let fileStore else { return (.ok, .ok) }
        let draftLoaded = fileStore.loadDraft()
        let queueLoaded = fileStore.loadQueue()
        let draft = migrateDraftIfAvailable(draftLoaded)
        let queue = migrateQueueIfAvailable(queueLoaded)
        return (draft.result, queue.result)
    }

    @discardableResult
    func saveQueued(_ value: Data?) -> LocalStoreWriteResult {
        if let value, value.isEmpty { return .failed(.encoding) }
        guard let fileStore else {
            if let value { defaults.set(value, forKey: key + Self.queuedSuffix) }
            else { defaults.removeObject(forKey: key + Self.queuedSuffix) }
            return .ok
        }
        let result = fileStore.saveQueue(value)
        if result.succeeded { defaults.removeObject(forKey: key + Self.queuedSuffix) }
        return result
    }

    func loadQueueUserPaused() -> Bool {
        defaults.bool(forKey: key + ".queueUserPaused")
    }

    @discardableResult
    func saveQueueUserPaused(_ paused: Bool) -> LocalStoreWriteResult {
        let name = key + ".queueUserPaused"
        if paused { defaults.set(true, forKey: name) }
        else { defaults.removeObject(forKey: name) }
        return defaults.bool(forKey: name) == paused ? .ok : .failed(.diskWrite)
    }

    @discardableResult
    func remove() -> LocalStoreWriteResult {
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: key + Self.queuedSuffix)
        defaults.removeObject(forKey: key + ".pending")
        defaults.removeObject(forKey: key + ".activeRun")
        defaults.removeObject(forKey: key + ".checkpoint")
        defaults.removeObject(forKey: key + ".outcome")
        defaults.removeObject(forKey: key + ".runArchives")
        defaults.removeObject(forKey: key + ".attachments")
        defaults.removeObject(forKey: key + ".queueUserPaused")
        if let legacy = legacyKey { defaults.removeObject(forKey: legacy) }
        return fileStore?.remove() ?? .ok
    }

    @discardableResult
    static func removeAll(instanceID: String, accountScope: String,
                          defaults: UserDefaults = .standard,
                          fileRootDirectory: URL = LocalDataFileStore.defaultRoot) -> LocalStoreWriteResult {
        let legacyBaseURL = legacyBaseURL(instanceID: instanceID)
        for name in defaults.dictionaryRepresentation().keys {
            let isLegacy = name.hasPrefix(legacyPrefix)
            guard name.hasPrefix(prefix) || isLegacy else { continue }
            guard let tuple = decodeTuple(name) else { continue }
            if isLegacy {
                guard let legacyBaseURL, tuple.count >= 2,
                      tuple[0] == legacyBaseURL else { continue }
                defaults.removeObject(forKey: name)
                continue
            }
            guard tuple.count >= 2, tuple[0] == instanceID, tuple[1] == accountScope else { continue }
            defaults.removeObject(forKey: name)
        }
        return LocalDataFileStore.removeAll(instanceID: instanceID, accountScope: accountScope,
                                            rootDirectory: fileRootDirectory)
    }

    @discardableResult
    static func removeSession(instanceID: String, accountScope: String, sessionID: String,
                              defaults: UserDefaults = .standard,
                              fileRootDirectory: URL = LocalDataFileStore.defaultRoot) -> LocalStoreWriteResult {
        let fileStore = LocalDataFileStore(instanceID: instanceID, accountScope: accountScope,
                                           sessionID: sessionID, rootDirectory: fileRootDirectory)
        return ChatDraftStore(
            instanceID: instanceID, accountScope: accountScope, sessionID: sessionID,
            legacyBaseURL: nil, defaults: defaults, fileStore: fileStore).remove()
    }

    private static let prefix = "HermesNative.chatDraft.v2."
    private static let legacyPrefix = "HermesNative.chatDraft.v1."
    private static let queuedSuffix = ".queued"

    private func migrateDraftIfAvailable(
        _ loaded: (value: String?, result: LocalStoreWriteResult)
    ) -> (value: String, result: LocalStoreWriteResult) {
        guard loaded.value == nil,
              let legacy = defaults.string(forKey: key), !legacy.isEmpty else {
            return ("", loaded.result)
        }
        guard loaded.result.succeeded, let fileStore else { return (legacy, loaded.result) }
        let written = fileStore.saveDraft(legacy)
        guard written.succeeded else { return (legacy, written) }
        defaults.removeObject(forKey: key)
        return (legacy, .ok)
    }

    private func migrateQueueIfAvailable(
        _ loaded: (value: Data?, result: LocalStoreWriteResult)
    ) -> (value: Data?, result: LocalStoreWriteResult) {
        guard loaded.value == nil,
              let legacy = defaults.data(forKey: key + Self.queuedSuffix) else {
            return (nil, loaded.result)
        }
        guard loaded.result.succeeded, let fileStore else { return (legacy, loaded.result) }
        let written = fileStore.saveQueue(legacy)
        guard written.succeeded else { return (legacy, written) }
        defaults.removeObject(forKey: key + Self.queuedSuffix)
        return (legacy, .ok)
    }

    private static func decodeTuple(_ name: String) -> [String]? {
        let suffixes = [".queueUserPaused", ".runArchives", ".checkpoint",
                        ".attachments", ".activeRun", ".pending", ".outcome", queuedSuffix]
        guard let encoded = ScopedKey.tupleSuffix(
            name, prefixes: [prefix, legacyPrefix], suffixes: suffixes) else { return nil }
        return ScopedKey.decodeLegacyTuple(encoded)
    }
}
