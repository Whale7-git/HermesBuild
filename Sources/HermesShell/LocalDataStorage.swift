import Foundation

#if os(Linux)
import Glibc
#endif

enum LocalStoreWriteFailure: String, Error, Equatable, Sendable {
    case encoding
    case payloadTooLarge
    case diskWrite
    case backupProtection
    case corruptFile
}

struct LocalStoreWriteResult: Equatable, Sendable {
    let failure: LocalStoreWriteFailure?

    static let ok = LocalStoreWriteResult(failure: nil)
    var succeeded: Bool { failure == nil }

    static func failed(_ failure: LocalStoreWriteFailure) -> LocalStoreWriteResult {
        LocalStoreWriteResult(failure: failure)
    }
}

enum LocalDataKind: String, CaseIterable, Hashable, Sendable {
    case draft
    case queue
    case historyCache
    case runRecovery
}

enum LocalDataRecord: String, CaseIterable, Hashable, Sendable {
    case activeRun, runOutcome, runArchive, pendingSend, queuePause, queuedTurns
    case draft, attachmentDraft, historyCache

    var kind: LocalDataKind {
        switch self {
        case .activeRun, .runOutcome, .runArchive: return .runRecovery
        case .pendingSend, .queuePause, .queuedTurns: return .queue
        case .draft, .attachmentDraft: return .draft
        case .historyCache: return .historyCache
        }
    }

    static func primary(for kind: LocalDataKind) -> Self {
        switch kind {
        case .runRecovery: return .activeRun
        case .queue: return .queuedTurns
        case .draft: return .draft
        case .historyCache: return .historyCache
        }
    }
}

struct LocalDataIssue: Equatable, Sendable {
    let kind: LocalDataKind
    let failure: LocalStoreWriteFailure
    let observedAt: Date
}

struct StoredRunArchive: Codable, Equatable, Sendable {
    let runID: String
    let payload: Data
}

struct LocalDataFileStore: Sendable {
    typealias DestinationReadBackVerifier = @Sendable (_ url: URL, _ expected: Data) -> Bool
    typealias DestinationRemoveVerifier = @Sendable (_ url: URL) -> Bool

    struct Statistics: Equatable, Sendable {
        let files: Int
        let payloadBytes: Int64
        let corruptFiles: Int
        var directoryUnreadable = false

        var isHealthy: Bool { corruptFiles == 0 && !directoryUnreadable }
    }

    private struct Envelope: Codable {
        let version: Int
        let scopeHash: String
        let namespaceHash: String
        let payload: Data
    }

    private enum Loaded<T> {
        case missing
        case value(T)
        case invalid
    }

    private static let version = 1
    private static let maxDraftBytes = 2 * 1024 * 1024
    private static let maxQueueBytes = 16 * 1024 * 1024
    private static let maxActiveRunBytes = 128 * 1024
    static let maxCheckpointBytes = 4 * 1024 * 1024
    static let maxRunArchiveBytes = 16 * 1024 * 1024
    private static let maxAttachmentDraftBytes = 48 * 1024 * 1024

    let root: URL
    let scopeHash: String
    let namespaceHash: String
    private let sessionID: String
    private let destinationReadBackVerifier: DestinationReadBackVerifier
    private let destinationRemoveVerifier: DestinationRemoveVerifier

    init(instanceID: String, accountScope: String, sessionID: String,
         rootDirectory: URL = LocalDataFileStore.defaultRoot,
         destinationReadBackVerifier: @escaping DestinationReadBackVerifier = {
             url, expected in (try? Data(contentsOf: url)) == expected
         },
         destinationRemoveVerifier: @escaping DestinationRemoveVerifier = { _ in true }) {
        root = rootDirectory
        self.sessionID = sessionID
        let scope = StorageScope(instanceID: instanceID, accountScope: accountScope,
                                 sessionID: sessionID)
        scopeHash = scope.sessionHash
        namespaceHash = scope.namespaceHash
        self.destinationReadBackVerifier = destinationReadBackVerifier
        self.destinationRemoveVerifier = destinationRemoveVerifier
    }

    static var defaultRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("HermesNativeLocal-v1", isDirectory: true)
    }

    var draftURL: URL {
        root.appendingPathComponent("draft-\(namespaceHash)-\(scopeHash).json")
    }
    var queueURL: URL {
        root.appendingPathComponent("queue-\(namespaceHash)-\(scopeHash).json")
    }

    var pendingURL: URL {
        root.appendingPathComponent("pending-\(namespaceHash)-\(scopeHash).json")
    }

    var activeRunURL: URL {
        root.appendingPathComponent("active-run-\(namespaceHash)-\(scopeHash).json")
    }

    var recoveryIndexURL: URL {
        root.appendingPathComponent("recovery-index-\(namespaceHash)-\(scopeHash).json")
    }

    private func ensureRecoveryIndex() -> LocalStoreWriteResult {
        let value = Data(sessionID.utf8)
        if case .value(let existing) = loadData(recoveryIndexURL, maxBytes: 16 * 1024),
           existing == value { return .ok }
        return save(value, to: recoveryIndexURL, maxBytes: 16 * 1024)
    }

    private func removeRecoveryIndexIfSettled() {
        let pending = loadPending(), accepted = loadActiveRun()
        if pending.result.succeeded, accepted.result.succeeded,
           pending.value == nil, accepted.value == nil {
            _ = remove(recoveryIndexURL)
        }
    }

    struct RecoveryIndexInspection: Equatable, Sendable {
        var sessions: Set<String> = []
        var directoryUnreadable = false
        var corruptMarkers = 0
        var isHealthy: Bool { !directoryUnreadable && corruptMarkers == 0 }
    }

    static func recoverySessions(instanceID: String, accountScope: String,
                                 rootDirectory: URL = defaultRoot) -> Set<String> {
        inspectRecoverySessions(instanceID: instanceID, accountScope: accountScope,
                                rootDirectory: rootDirectory).sessions
    }

    static func inspectRecoverySessions(instanceID: String, accountScope: String,
                                        rootDirectory: URL = defaultRoot) -> RecoveryIndexInspection {
        let namespace = StorageScope(instanceID: instanceID,
                                     accountScope: accountScope).namespaceHash
        let prefix = "recovery-index-\(namespace)-"
        var result = RecoveryIndexInspection()
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: rootDirectory.path)
        } catch {
            let error = error as NSError
            if error.domain == NSCocoaErrorDomain &&
                (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) &&
                !FileManager.default.fileExists(atPath: rootDirectory.path) {
                return result
            }
            result.directoryUnreadable = true
            return result
        }
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(".json") {
            let url = rootDirectory.appendingPathComponent(name)
            guard let envelope = readEnvelope(url, maxBytes: 16 * 1024),
                  envelope.version == version, envelope.namespaceHash == namespace,
                  let session = String(data: envelope.payload, encoding: .utf8), !session.isEmpty else {
                result.corruptMarkers += 1
                continue
            }
            let store = LocalDataFileStore(instanceID: instanceID, accountScope: accountScope,
                sessionID: session, rootDirectory: rootDirectory)
            guard name == store.recoveryIndexURL.lastPathComponent,
                  envelope.scopeHash == store.scopeHash else {
                result.corruptMarkers += 1
                continue
            }
            if FileManager.default.fileExists(atPath: store.pendingURL.path) ||
                FileManager.default.fileExists(atPath: store.activeRunURL.path) {
                result.sessions.insert(session)
            }
        }
        return result
    }

    var outcomeURL: URL {
        root.appendingPathComponent("run-outcome-\(namespaceHash)-\(scopeHash).json")
    }

    func loadRunOutcome() -> (value: Data?, result: LocalStoreWriteResult) {
        switch loadData(outcomeURL, maxBytes: 128 * 1024) {
        case .missing: return (nil, .ok)
        case .value(let data): return (data, .ok)
        case .invalid: return (nil, .failed(.corruptFile))
        }
    }

    func saveRunOutcome(_ value: Data?) -> LocalStoreWriteResult {
        guard let value else { return remove(outcomeURL) }
        return save(value, to: outcomeURL, maxBytes: 128 * 1024)
    }

    var checkpointURL: URL {
        root.appendingPathComponent("checkpoint-\(namespaceHash)-\(scopeHash).json")
    }

    func loadCheckpoint() -> (value: Data?, result: LocalStoreWriteResult) {
        switch loadData(checkpointURL, maxBytes: Self.maxCheckpointBytes) {
        case .missing: return (nil, .ok)
        case .value(let data): return (data, .ok)
        case .invalid: return (nil, .failed(.corruptFile))
        }
    }

    func saveCheckpoint(_ value: Data?) -> LocalStoreWriteResult {
        guard let value else { return remove(checkpointURL) }
        return save(value, to: checkpointURL, maxBytes: Self.maxCheckpointBytes)
    }

    private var runArchivePrefix: String { "run-archive-\(namespaceHash)-" }

    func runArchiveURL(runID: String) -> URL {
        root.appendingPathComponent(
            runArchivePrefix + ScopedKey.legacyDigest([runID]) + "-" + scopeHash + ".json")
    }

    private func runArchiveFiles() throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(atPath: root.path)
                .filter { $0.hasPrefix(runArchivePrefix) && $0.hasSuffix("-" + scopeHash + ".json") }
                .sorted().map { root.appendingPathComponent($0) }
        } catch {
            if Self.isMissingFile(error) { return [] }
            throw error
        }
    }

    func loadRunArchives() -> (value: [StoredRunArchive], result: LocalStoreWriteResult) {
        guard let urls = try? runArchiveFiles() else { return ([], .failed(.diskWrite)) }
        var records: [StoredRunArchive] = []
        var ids = Set<String>()
        var invalid = false
        for url in urls {
            guard case .value(let data) = loadData(url, maxBytes: Self.maxRunArchiveBytes),
                  let record = try? JSONDecoder().decode(StoredRunArchive.self, from: data),
                  !record.runID.isEmpty, !record.payload.isEmpty,
                  runArchiveURL(runID: record.runID).lastPathComponent == url.lastPathComponent,
                  ids.insert(record.runID).inserted else {
                invalid = true
                continue
            }
            records.append(record)
        }
        return (records, invalid ? .failed(.corruptFile) : .ok)
    }

    func saveRunArchive(_ record: StoredRunArchive) -> LocalStoreWriteResult {
        guard !record.runID.isEmpty, !record.payload.isEmpty,
              let bytes = try? JSONEncoder().encode(record) else { return .failed(.encoding) }
        let url = runArchiveURL(runID: record.runID)
        switch loadData(url, maxBytes: Self.maxRunArchiveBytes) {
        case .invalid: return .failed(.corruptFile)
        case .value(let previous):
            guard let old = try? JSONDecoder().decode(StoredRunArchive.self, from: previous),
                  old.runID == record.runID else { return .failed(.corruptFile) }
            if old == record { return .ok }
            return .failed(.corruptFile)
        case .missing: break
        }
        return save(bytes, to: url, maxBytes: Self.maxRunArchiveBytes)
    }

    func removeRunArchive(runID: String) -> LocalStoreWriteResult {
        guard !runID.isEmpty else { return .failed(.encoding) }
        let url = runArchiveURL(runID: runID)
        switch loadData(url, maxBytes: Self.maxRunArchiveBytes) {
        case .missing: return .ok
        case .invalid: return .failed(.corruptFile)
        case .value(let data):
            guard let record = try? JSONDecoder().decode(StoredRunArchive.self, from: data),
                  record.runID == runID else { return .failed(.corruptFile) }
            return remove(url)
        }
    }

    private var gatewayOutputPrefix: String { "gateway-output-\(namespaceHash)-" }
    func gatewayOutputURL(runID: String) -> URL {
        root.appendingPathComponent(
            gatewayOutputPrefix + ScopedKey.legacyDigest([runID]) + "-" + scopeHash + ".json")
    }

    func loadGatewayOutput(runID: String) -> (value: String?, result: LocalStoreWriteResult) {
        switch loadString(gatewayOutputURL(runID: runID), maxBytes: Self.maxRunArchiveBytes) {
        case .missing: return (nil, .ok)
        case .value(let text): return (text, .ok)
        case .invalid: return (nil, .failed(.corruptFile))
        }
    }

    func saveGatewayOutput(runID: String, text: String) -> LocalStoreWriteResult {
        guard !runID.isEmpty, !text.isEmpty else { return .failed(.encoding) }
        let old = loadGatewayOutput(runID: runID)
        guard old.result.succeeded else { return old.result }
        if let previous = old.value {
            return previous == text ? .ok : .failed(.corruptFile)
        }
        return save(Data(text.utf8), to: gatewayOutputURL(runID: runID),
                    maxBytes: Self.maxRunArchiveBytes)
    }

    func removeGatewayOutput(runID: String) -> LocalStoreWriteResult {
        remove(gatewayOutputURL(runID: runID))
    }

    private var outboxAttachmentPrefix: String { "outbox-attachment-\(namespaceHash)-" }

    func outboxAttachmentURL(turnID: String) -> URL {
        root.appendingPathComponent(
            outboxAttachmentPrefix + ScopedKey.legacyDigest([turnID]) + "-" + scopeHash + ".json")
    }

    func loadOutboxAttachment(turnID: String) -> (value: Data?, result: LocalStoreWriteResult) {
        guard !turnID.isEmpty else { return (nil, .failed(.encoding)) }
        switch loadData(outboxAttachmentURL(turnID: turnID), maxBytes: Self.maxAttachmentDraftBytes) {
        case .missing: return (nil, .ok)
        case .value(let value): return (value, .ok)
        case .invalid: return (nil, .failed(.corruptFile))
        }
    }

    func saveOutboxAttachment(turnID: String, value: Data?) -> LocalStoreWriteResult {
        guard !turnID.isEmpty else { return .failed(.encoding) }
        let url = outboxAttachmentURL(turnID: turnID)
        guard let value else { return remove(url) }
        return save(value, to: url, maxBytes: Self.maxAttachmentDraftBytes)
    }

    func isOutboxAttachmentFile(_ fileName: String, turnID: String) -> Bool {
        !turnID.isEmpty && outboxAttachmentURL(turnID: turnID).lastPathComponent == fileName
    }

    func loadOutboxAttachments() -> (values: [String: Data], result: LocalStoreWriteResult) {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        } catch {
            return Self.isMissingFile(error) ? ([:], .ok) : ([:], .failed(.diskWrite))
        }
        var values: [String: Data] = [:]
        for name in names where name.hasPrefix(outboxAttachmentPrefix) &&
            name.hasSuffix("-" + scopeHash + ".json") {
            let url = root.appendingPathComponent(name)
            switch loadData(url, maxBytes: Self.maxAttachmentDraftBytes) {
            case .value(let data):
                values[url.lastPathComponent] = data
            case .missing:
                continue
            case .invalid:
                return ([:], .failed(.corruptFile))
            }
        }
        return (values, .ok)
    }

    var attachmentDraftURL: URL {
        root.appendingPathComponent("attachments-\(namespaceHash)-\(scopeHash).json")
    }

    func loadActiveRun() -> (value: Data?, result: LocalStoreWriteResult) {
        switch loadData(activeRunURL, maxBytes: Self.maxActiveRunBytes) {
        case .missing: return (nil, .ok)
        case .value(let value): return (value, .ok)
        case .invalid: return (nil, .failed(.corruptFile))
        }
    }

    func saveActiveRun(_ value: Data?) -> LocalStoreWriteResult {
        guard let value else {
            let result = remove(activeRunURL)
            if result.succeeded { removeRecoveryIndexIfSettled() }
            return result
        }
        let index = ensureRecoveryIndex()
        guard index.succeeded else { return index }
        return save(value, to: activeRunURL, maxBytes: Self.maxActiveRunBytes)
    }

    func loadAttachmentDraft() -> (value: Data?, result: LocalStoreWriteResult) {
        switch loadData(attachmentDraftURL, maxBytes: Self.maxAttachmentDraftBytes) {
        case .missing: return (nil, .ok)
        case .value(let value): return (value, .ok)
        case .invalid: return (nil, .failed(.corruptFile))
        }
    }

    func saveAttachmentDraft(_ value: Data?) -> LocalStoreWriteResult {
        guard let value else { return remove(attachmentDraftURL) }
        return save(value, to: attachmentDraftURL, maxBytes: Self.maxAttachmentDraftBytes)
    }

    func loadPending() -> (value: Data?, result: LocalStoreWriteResult) {
        switch loadData(pendingURL, maxBytes: Self.maxQueueBytes) {
        case .missing: return (nil, .ok)
        case .value(let value): return (value, .ok)
        case .invalid: return (nil, .failed(.corruptFile))
        }
    }

    func savePending(_ value: Data?) -> LocalStoreWriteResult {
        guard let value else {
            let result = remove(pendingURL)
            if result.succeeded { removeRecoveryIndexIfSettled() }
            return result
        }
        let index = ensureRecoveryIndex()
        guard index.succeeded else { return index }
        return save(value, to: pendingURL, maxBytes: Self.maxQueueBytes)
    }

    func loadDraft() -> (value: String?, result: LocalStoreWriteResult) {
        switch loadString(draftURL, maxBytes: Self.maxDraftBytes) {
        case .missing:
            return (nil, .ok)
        case .value(let value):
            return (value, .ok)
        case .invalid:
            return (nil, .failed(.corruptFile))
        }
    }

    func loadQueue() -> (value: Data?, result: LocalStoreWriteResult) {
        switch loadData(queueURL, maxBytes: Self.maxQueueBytes) {
        case .missing:
            return (nil, .ok)
        case .value(let value):
            return (value, .ok)
        case .invalid:
            return (nil, .failed(.corruptFile))
        }
    }

    func validate() -> LocalStoreWriteResult {
        let draft = loadDraft().result
        if !draft.succeeded { return draft }
        let queue = loadQueue().result
        if !queue.succeeded { return queue }
        let active = loadActiveRun().result
        guard active.succeeded else { return active }
        let attachments = loadAttachmentDraft().result
        return attachments.succeeded ? loadRunArchives().result : attachments
    }

    func saveDraft(_ value: String) -> LocalStoreWriteResult {
        guard let data = value.data(using: .utf8) else {
            return .failed(.encoding)
        }
        return save(data, to: draftURL, maxBytes: Self.maxDraftBytes)
    }

    func saveQueue(_ value: Data?) -> LocalStoreWriteResult {
        guard let value else { return remove(queueURL) }
        return save(value, to: queueURL, maxBytes: Self.maxQueueBytes)
    }

    func removeDraft() -> LocalStoreWriteResult { remove(draftURL) }

    func remove() -> LocalStoreWriteResult {
        let first = remove(draftURL)
        let second = remove(queueURL)
        let third = remove(pendingURL)
        let fourth = remove(activeRunURL)
        let fifth = remove(attachmentDraftURL)
        let sixth = remove(checkpointURL)
        let seventh = remove(recoveryIndexURL)
        let eighth = remove(outcomeURL)
        if !first.succeeded { return first }
        if !second.succeeded { return second }
        if !third.succeeded { return third }
        if !fourth.succeeded { return fourth }
        if !fifth.succeeded { return fifth }
        if !sixth.succeeded { return sixth }
        if !seventh.succeeded { return seventh }
        if !eighth.succeeded { return eighth }
        guard let archives = try? runArchiveFiles() else { return .failed(.diskWrite) }
        for url in archives {
            let result = remove(url)
            if !result.succeeded { return result }
        }
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: root.path) }
        catch {
            return Self.isMissingFile(error) ? .ok : .failed(.diskWrite)
        }
        for name in names where (name.hasPrefix(gatewayOutputPrefix) || name.hasPrefix(outboxAttachmentPrefix)) &&
            name.hasSuffix("-" + scopeHash + ".json") {
            let result = remove(root.appendingPathComponent(name))
            if !result.succeeded { return result }
        }
        return .ok
    }

    static func removeAll(instanceID: String, accountScope: String,
                          rootDirectory: URL) -> LocalStoreWriteResult {
        let target = StorageScope(instanceID: instanceID,
                                  accountScope: accountScope).namespaceHash
        let manager = FileManager.default
        guard manager.fileExists(atPath: rootDirectory.path) else { return .ok }
        do {
            _ = try manager.contentsOfDirectory(atPath: rootDirectory.path)
        } catch {
            return .failed(.diskWrite)
        }
        guard let urls = try? manager.contentsOfDirectory(
            at: rootDirectory, includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]) else { return .failed(.diskWrite) }
        var failure: LocalStoreWriteFailure?
        for url in urls where Self.belongs(url, to: target) {
            do {
                try manager.removeItem(at: url)
            } catch {
                failure = .diskWrite
            }
        }
        return failure.map(LocalStoreWriteResult.failed) ?? .ok
    }

    static func statistics(instanceID: String, accountScope: String,
                           rootDirectory: URL) -> Statistics {
        let target = StorageScope(instanceID: instanceID,
                                  accountScope: accountScope).namespaceHash
        let manager = FileManager.default
        let names: [String]
        do {
            names = try manager.contentsOfDirectory(atPath: rootDirectory.path)
        } catch {
            return Statistics(files: 0, payloadBytes: 0, corruptFiles: 0,
                              directoryUnreadable: !isMissingFile(error))
        }
        var files = 0
        var bytes: Int64 = 0
        var corrupt = 0
        for name in names where name.hasSuffix(".json") {
            let url = rootDirectory.appendingPathComponent(name)
            guard Self.belongs(url, to: target) else { continue }
            guard let limit = statisticsLimit(name: name, namespace: target),
                  let envelope = readEnvelope(url, maxBytes: limit),
                  envelope.version == version, envelope.namespaceHash == target,
                  name.hasSuffix("-" + envelope.scopeHash + ".json") else {
                corrupt += 1
                continue
            }
            files += 1
            bytes += Int64(envelope.payload.count)
        }
        return Statistics(files: files, payloadBytes: bytes, corruptFiles: corrupt)
    }

    private static func statisticsLimit(name: String, namespace: String) -> Int? {
        let types: [(String, Int)] = [
            ("draft", maxDraftBytes), ("queue", maxQueueBytes), ("pending", maxQueueBytes),
            ("active-run", maxActiveRunBytes), ("attachments", maxAttachmentDraftBytes),
            ("checkpoint", maxCheckpointBytes), ("recovery-index", 16 * 1024),
            ("run-outcome", 128 * 1024), ("run-archive", maxRunArchiveBytes),
            ("gateway-output", maxRunArchiveBytes), ("outbox-attachment", maxAttachmentDraftBytes)
        ]
        return types.first { name.hasPrefix($0.0 + "-" + namespace + "-") }?.1
    }

    private static func isMissingFile(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == NSCocoaErrorDomain &&
            (ns.code == NSFileNoSuchFileError || ns.code == NSFileReadNoSuchFileError)
    }

    private func save(_ payload: Data, to url: URL, maxBytes: Int) -> LocalStoreWriteResult {
        guard payload.count <= maxBytes else { return .failed(.payloadTooLarge) }
        let manager = FileManager.default
        let directory = url.deletingLastPathComponent()
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return .failed(.diskWrite)
        }
        var directoryURL = directory
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        #if os(iOS)
        do {
            try directoryURL.setResourceValues(excluded)
        } catch {
            return .failed(.backupProtection)
        }
        #else
        try? directoryURL.setResourceValues(excluded)
        #endif

        let envelope = Envelope(version: Self.version, scopeHash: scopeHash,
                                namespaceHash: namespaceHash, payload: payload)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let encoded = try? encoder.encode(envelope) else {
            return .failed(.encoding)
        }
        let temporary = directory.appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? manager.removeItem(at: temporary) }
        let backup = directory.appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString).backup")
        var keepBackup = false
        var previousEncoded: Data?
        defer {
            if !keepBackup { try? manager.removeItem(at: backup) }
        }
        do {
            #if os(iOS)
            try encoded.write(to: temporary, options: [.completeFileProtection])
            var temporaryURL = temporary
            try temporaryURL.setResourceValues(excluded)
            #else
            try encoded.write(to: temporary, options: [])
            #endif
            guard let temporaryReadBack = try? Data(contentsOf: temporary),
                  temporaryReadBack == encoded,
                  Self.readEnvelope(temporary, maxBytes: maxBytes)?.scopeHash == scopeHash else {
                return .failed(.diskWrite)
            }
            let hadExistingValue = manager.fileExists(atPath: url.path)
            if hadExistingValue { previousEncoded = try Data(contentsOf: url) }
            if let existing = previousEncoded {
                if Self.readEnvelope(url, maxBytes: maxBytes)?.scopeHash == scopeHash {
                    try manager.copyItem(at: url, to: backup)
                    guard let backupReadBack = try? Data(contentsOf: backup),
                          backupReadBack == existing,
                          Self.readEnvelope(backup, maxBytes: maxBytes)?.scopeHash == scopeHash else {
                        return .failed(.diskWrite)
                    }
                } else {
                    previousEncoded = nil
                }
            }
            #if os(Linux)
            guard Glibc.rename(temporary.path, url.path) == 0 else {
                return .failed(.diskWrite)
            }
            #else
            if manager.fileExists(atPath: url.path) {
                _ = try manager.replaceItemAt(url, withItemAt: temporary)
            } else {
                try manager.moveItem(at: temporary, to: url)
            }
            #endif
            let committedData = try? Data(contentsOf: url)
            let committedEnvelope = Self.readEnvelope(url, maxBytes: maxBytes)
            guard let committedData, committedData == encoded, let committedEnvelope,
                  committedEnvelope.scopeHash == scopeHash,
                  committedEnvelope.namespaceHash == namespaceHash,
                  destinationReadBackVerifier(url, committedData) else {
                if let previousEncoded {
                    if !Self.restoreCommittedValue(
                        previousEncoded, to: url, directory: directory) {
                        let preserved = Self.preserveBackup(backup, for: url, in: directory)
                        keepBackup = preserved || manager.fileExists(atPath: backup.path)
                    }
                } else {
                    try? manager.removeItem(at: url)
                }
                return .failed(.diskWrite)
            }
            return .ok
        } catch {
            if let previousEncoded {
                if !Self.restoreCommittedValue(
                    previousEncoded, to: url, directory: directory) {
                    let preserved = Self.preserveBackup(backup, for: url, in: directory)
                    keepBackup = preserved || manager.fileExists(atPath: backup.path)
                }
            }
            return .failed(.diskWrite)
        }
    }

    static func preserveBackup(_ backup: URL, for url: URL, in directory: URL) -> Bool {
        let manager = FileManager.default
        guard manager.fileExists(atPath: backup.path) else { return false }
        let recovery = directory.appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString).recovery")
        do {
            try manager.moveItem(at: backup, to: recovery)
            return true
        } catch {
            return false
        }
    }

    private static func restoreCommittedValue(
        _ value: Data, to url: URL, directory: URL
    ) -> Bool {
        let manager = FileManager.default
        let restore = directory.appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString).restore")
        defer { try? manager.removeItem(at: restore) }
        do {
            try value.write(to: restore, options: [])
            guard (try? Data(contentsOf: restore)) == value else { return false }
            #if os(Linux)
            guard Glibc.rename(restore.path, url.path) == 0 else { return false }
            #else
            if manager.fileExists(atPath: url.path) {
                _ = try manager.replaceItemAt(url, withItemAt: restore)
            } else {
                try manager.moveItem(at: restore, to: url)
            }
            #endif
            return (try? Data(contentsOf: url)) == value
        } catch {
            return false
        }
    }

    private func remove(_ url: URL) -> LocalStoreWriteResult {
        let manager = FileManager.default
        do {
            let attributes = try manager.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                return .failed(.diskWrite)
            }
            guard destinationRemoveVerifier(url) else {
                return .failed(.diskWrite)
            }
            try manager.removeItem(at: url)
        } catch {
            guard Self.isMissingFile(error) else { return .failed(.diskWrite) }
            do {
                _ = try manager.contentsOfDirectory(atPath: root.path)
            } catch {
                guard Self.isMissingFile(error) else { return .failed(.diskWrite) }
            }
        }
        return .ok
    }

    private func loadString(_ url: URL, maxBytes: Int) -> Loaded<String> {
        switch loadData(url, maxBytes: maxBytes) {
        case .missing: return .missing
        case .invalid: return .invalid
        case .value(let data):
            guard let value = String(data: data, encoding: .utf8) else { return .invalid }
            return .value(value)
        }
    }

    private func loadData(_ url: URL, maxBytes: Int) -> Loaded<Data> {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch {
            guard Self.isMissingFile(error) else { return .invalid }
            do {
                _ = try FileManager.default.contentsOfDirectory(atPath: root.path)
                return .missing
            } catch {
                return Self.isMissingFile(error) ? .missing : .invalid
            }
        }
        guard let envelope = Self.readEnvelope(url, maxBytes: maxBytes),
              envelope.version == Self.version,
              envelope.scopeHash == scopeHash,
              envelope.namespaceHash == namespaceHash else { return .invalid }
        return .value(envelope.payload)
    }

    private static func readEnvelope(_ url: URL, maxBytes: Int) -> Envelope? {
        let encodedLimit = maxBytes * 3 + 4096
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              size.int64Value > 0, size.int64Value <= Int64(encodedLimit),
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: encodedLimit + 1),
              data.count <= encodedLimit,
              let value = try? JSONDecoder().decode(Envelope.self, from: data),
              value.payload.count <= maxBytes else { return nil }
        return value
    }

    private static func belongs(_ url: URL, to namespaceHash: String) -> Bool {
        let name = url.lastPathComponent
        let prefix = "draft-\(namespaceHash)-"
        let queuePrefix = "queue-\(namespaceHash)-"
        return name.hasPrefix(prefix) || name.hasPrefix(queuePrefix)
            || name.hasPrefix("pending-\(namespaceHash)-")
            || name.hasPrefix("active-run-\(namespaceHash)-")
            || name.hasPrefix("attachments-\(namespaceHash)-")
            || name.hasPrefix("checkpoint-\(namespaceHash)-")
            || name.hasPrefix("recovery-index-\(namespaceHash)-")
            || name.hasPrefix("run-outcome-\(namespaceHash)-")
            || name.hasPrefix("run-archive-\(namespaceHash)-")
            || name.hasPrefix("gateway-output-\(namespaceHash)-")
            || name.hasPrefix("outbox-attachment-\(namespaceHash)-")
    }

}
