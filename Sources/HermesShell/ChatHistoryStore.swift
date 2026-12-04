import Foundation
import Synchronization

struct ChatHistoryRecord: Sendable {
    let sessionID: String
    var messages: [ChatMessage]
    var tools: [ChatTool]
    var olderOffset: Int
    var model: String?
    var usage: ChatUsage?
    var savedAt: Date
    var uncachedToolCount: Int = 0

    init(snapshot: ChatSnapshot, savedAt: Date = Date()) {
        sessionID = snapshot.sessionID
        messages = snapshot.messages
        tools = snapshot.tools
        olderOffset = snapshot.olderOffset
        model = snapshot.model
        usage = snapshot.usage
        self.savedAt = savedAt
    }

    mutating func prepend(_ snapshot: ChatSnapshot) {
        let messageIDs = Set(messages.map(\.id))
        messages.insert(contentsOf: snapshot.messages.filter { !messageIDs.contains($0.id) }, at: 0)
        let toolIDs = Set(tools.map(\.id))
        tools.insert(contentsOf: snapshot.tools.filter { !toolIDs.contains($0.id) }, at: 0)
        olderOffset = snapshot.olderOffset
        savedAt = Date()
    }
}

final class ChatHistoryStore: Sendable {
    enum WriteFailure: String, Hashable, Sendable {
        case serialization
        case sizeBudget
        case diskWrite
        case backupProtection
    }

    struct WriteReport: Sendable, Equatable {
        let failure: WriteFailure?
        var succeeded: Bool { failure == nil }
        static let ok = WriteReport(failure: nil)
        static func failed(_ failure: WriteFailure) -> WriteReport { WriteReport(failure: failure) }
    }

    private let report: (@Sendable (WriteReport) -> Void)?
    private let reportedFailures = ReportedFailures()

    private final class ReportedFailures: Sendable {
        private let values = Mutex<Set<WriteFailure>>([])

        func insert(_ failure: WriteFailure) -> Bool {
            values.withLock { $0.insert(failure).inserted }
        }
    }

    struct Policy: Sendable {
        var maxEntryBytes = 4 * 1024 * 1024
        var maxTotalBytes: Int64 = 64 * 1024 * 1024
        var maxAge: TimeInterval = 30 * 24 * 60 * 60
        var debounce: TimeInterval = 1
        var maxMessages = 1200
        var maxTools = 600
        var maxEntries = 512
        var maxResultFileBytes = 12 * 1024 * 1024
    }

    struct CleanupReport: Sendable, Equatable {
        let attempted: Int
        let removed: Int
        let failed: Int
        var succeeded: Bool { failed == 0 }
        static let empty = CleanupReport(attempted: 0, removed: 0, failed: 0)
    }

    struct Statistics: Sendable {
        let entries: Int
        let bytes: Int64
    }

    private struct Scope: Codable, Equatable, Sendable {
        let instanceID: String
        let sessionID: String
        let accountScope: String
        var storageScope: StorageScope { StorageScope(instanceID: instanceID, accountScope: accountScope, sessionID: sessionID) }
        var namespace: String { storageScope.namespaceHash }
        var filename: String { storageScope.sessionHash + ".json" }
    }

    private struct Message: Codable {
        var id: String
        var role: String
        var content: String
        var timestamp: Double?
        var sourceIndex: Int
        var attachmentPaths: [String]
        var displayKind: String?
        init?(_ value: ChatMessage) {
            guard let sourceIndex = value.sourceIndex, sourceIndex >= 0,
                  ["user", "assistant"].contains(value.role),
                  !value.id.hasPrefix("local-"), !value.id.hasPrefix("streaming:") else { return nil }
            id = value.id; role = value.role; content = value.content
            timestamp = value.timestamp.flatMap { $0.isFinite ? $0 : nil }
            self.sourceIndex = sourceIndex
            attachmentPaths = value.attachmentPaths
            displayKind = value.displayKind
        }
        var value: ChatMessage {
            ChatMessage(id: id, role: role, content: content, timestamp: timestamp,
                        sourceIndex: sourceIndex, attachmentPaths: attachmentPaths,
                        displayKind: displayKind)
        }
    }

    private struct Tool: Codable {
        let id: String
        let name: String
        let args: String
        let result: String
        let done: Bool
        let isError: Bool
        let afterMessageID: String?
        let omittedResultBytes: Int?
        let omittedArgsBytes: Int?
        let resultFileID: String?
        init(_ value: ChatTool, omitResult: Bool = false, omitArgs: Bool = false,
             resultFileID: String? = nil) {
            id = value.id; name = value.name
            args = omitArgs ? "" : value.args
            result = omitResult ? "" : value.result
            done = value.done; isError = value.isError; afterMessageID = value.afterMessageID
            omittedResultBytes = value.uncachedResultBytes
                ?? (omitResult && !value.result.isEmpty ? value.result.utf8.count : nil)
            omittedArgsBytes = value.uncachedArgsBytes
                ?? (omitArgs && !value.args.isEmpty ? value.args.utf8.count : nil)
            self.resultFileID = resultFileID
        }
        var value: ChatTool {
            ChatTool(id: id, name: name, args: args, result: result, done: done,
                     isError: isError, afterMessageID: afterMessageID,
                     uncachedResultBytes: omittedResultBytes, uncachedArgsBytes: omittedArgsBytes)
        }
    }

    private struct ResultFile: Codable {
        let scope: Scope
        let toolID: String
        let fingerprint: String
        let result: String
    }

    private struct Usage: Codable {
        let inputTokens: Int?
        let outputTokens: Int?
        let promptTokens: Int?
        let contextLength: Int?
        let cost: Double?
        let estimated: Bool
        init(_ value: ChatUsage) {
            inputTokens = value.inputTokens; outputTokens = value.outputTokens
            promptTokens = value.promptTokens; contextLength = value.contextLength
            cost = value.cost; estimated = value.estimated
        }
        var value: ChatUsage {
            var fields: [String: Any] = ["last_prompt_tokens_estimated": estimated]
            fields["input_tokens"] = inputTokens
            fields["output_tokens"] = outputTokens
            fields["last_prompt_tokens"] = promptTokens
            fields["context_length"] = contextLength
            fields["estimated_cost"] = cost
            return ChatUsage(fields: fields)
        }
    }

    private struct Envelope: Codable {
        let version: Int
        let scope: Scope
        let savedAt: Date
        var messages: [Message]
        var tools: [Tool]
        var olderOffset: Int
        var omittedToolCount: Int?
        let model: String?
        let usage: Usage?
        var value: ChatHistoryRecord {
            ChatHistoryRecord(sessionID: scope.sessionID, messages: messages.map(\.value), tools: tools.map(\.value),
                              olderOffset: olderOffset, model: model, usage: usage?.value, savedAt: savedAt,
                              uncachedToolCount: omittedToolCount ?? 0)
        }
    }

    private struct PendingWrite: Sendable {
        let token: UUID
        let namespace: String
        let generation: UInt
        let sessionGeneration: UInt
        let root: URL
        let scope: Scope
        let record: ChatHistoryRecord
        let policy: Policy
        let task: Task<Void, Never>
    }

    private struct PublicationState: Sendable {
        var publishedGeneration: UInt = 0
        var sessionGenerations: [String: UInt] = [:]
        var retired = Set<String>()
        var generation: UInt = 0
    }

    private static let queue = DispatchQueue(label: "HermesNative.history-cache", qos: .utility)
    private static let publication = Mutex(PublicationState())
    private static let pendingWrites = Mutex<[String: PendingWrite]>([:])
    private let scope: Scope
    private let root: URL
    private let policy: Policy
    private let generation: UInt
    private let sessionGeneration: UInt

    init(instanceID: String, sessionID: String, accountScope: String,
         rootDirectory: URL? = nil, policy: Policy = Policy(),
         report: (@Sendable (WriteReport) -> Void)? = nil) {
        let scope = Scope(instanceID: instanceID, sessionID: sessionID, accountScope: accountScope)
        let root = rootDirectory ?? Self.defaultDirectory
        let generations = Self.publication.withLock { state in
            (state.publishedGeneration, state.sessionGenerations[scope.filename] ?? 0)
        }
        self.scope = scope
        self.root = root
        self.policy = policy
        self.report = report
        generation = generations.0
        sessionGeneration = generations.1
    }

    func load() async -> ChatHistoryRecord? {
        await withCheckedContinuation { continuation in
            Self.queue.async {
                guard self.valid else { continuation.resume(returning: nil); return }
                let url = self.root.appendingPathComponent(self.scope.filename)
                let result = Self.read(url: url, policy: self.policy)
                let restored = result?.scope == self.scope
                    ? result.map { Self.restoreResults($0, root: self.root, policy: self.policy) } : nil
                continuation.resume(returning: restored)
                Self.queue.async { Self.clean(root: self.root, policy: self.policy) }
            }
        }
    }

    func schedule(_ record: ChatHistoryRecord) {
        Self.queue.async {
            guard self.valid else { return }
            let key = self.root.appendingPathComponent(self.scope.filename).path
            Self.pendingWrites.withLock { pending in
                pending.removeValue(forKey: key)?.task.cancel()
            }
            let token = UUID()
            let task = Task {
                do {
                    try await Task.sleep(for: .seconds(max(0, self.policy.debounce)))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                Self.queue.async {
                    let report = Self.writePending(key: key, token: token)
                    self.publish(report)
                }
            }
            let pending = PendingWrite(token: token, namespace: self.scope.namespace, generation: self.generation,
                                       sessionGeneration: self.sessionGeneration,
                                       root: self.root, scope: self.scope, record: record,
                                       policy: self.policy, task: task)
            Self.pendingWrites.withLock { $0[key] = pending }
        }
    }

    func flush() async {
        await withCheckedContinuation { continuation in
            Self.queue.async {
                let key = self.root.appendingPathComponent(self.scope.filename).path
                if self.valid {
                    let report = Self.writePending(key: key)
                    self.publish(report)
                }
                continuation.resume()
            }
        }
    }

    private func publish(_ report: WriteReport) {
        guard let failure = report.failure else { return }
        guard reportedFailures.insert(failure) else { return }
        self.report?(report)
    }

    private static func cacheFiles(in root: URL, extensions: Set<String>) -> [URL]? {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: root.path, isDirectory: &isDirectory) else { return [] }
        guard isDirectory.boolValue,
              let urls = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return nil }
        return urls.filter { extensions.contains($0.pathExtension) }
    }

    private static func removeFiles(_ urls: [URL]) -> CleanupReport {
        let manager = FileManager.default
        var removed = 0
        var failed = 0
        for url in urls {
            do {
                try manager.removeItem(at: url)
                if manager.fileExists(atPath: url.path) { failed += 1 }
                else { removed += 1 }
            } catch { failed += 1 }
        }
        return CleanupReport(attempted: urls.count, removed: removed, failed: failed)
    }

    private static func merge(_ reports: [CleanupReport]) -> CleanupReport {
        CleanupReport(
            attempted: reports.reduce(0) { $0 + $1.attempted },
            removed: reports.reduce(0) { $0 + $1.removed },
            failed: reports.reduce(0) { $0 + $1.failed })
    }

    @discardableResult
    static func remove(instanceID: String, accountScope: String,
                       rootDirectory: URL? = nil) async -> CleanupReport {
        await withCheckedContinuation { continuation in
            queue.async {
                let namespace = StorageScope(instanceID: instanceID, accountScope: accountScope).namespaceHash
                Self.publication.withLock { state -> Void in
                    state.retired.insert(namespace)
                }
                let cancelled = Self.pendingWrites.withLock { pending in
                    let keys = pending.keys.filter { pending[$0]?.namespace == namespace }
                    return keys.compactMap { pending.removeValue(forKey: $0) }
                }
                cancelled.forEach { $0.task.cancel() }
                let directory = rootDirectory ?? defaultDirectory
                guard let urls = cacheFiles(in: directory, extensions: ["json"]) else {
                    continuation.resume(returning: CleanupReport(attempted: 0, removed: 0, failed: 1))
                    return
                }
                var reports: [CleanupReport] = []
                for url in urls {
                    guard let data = try? Data(contentsOf: url),
                          let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else {
                        reports.append(CleanupReport(attempted: 0, removed: 0, failed: 1))
                        continue
                    }
                    guard envelope.scope.namespace == namespace else { continue }
                    reports.append(removeFiles([url] + resultFiles(for: url, in: directory)))
                }
                continuation.resume(returning: merge(reports))
            }
        }
    }

    @discardableResult
    static func clearAll(rootDirectory: URL? = nil) async -> CleanupReport {
        await withCheckedContinuation { continuation in
            queue.async {
                Self.publication.withLock { state in
                    state.generation &+= 1
                    state.publishedGeneration = state.generation
                    state.sessionGenerations.removeAll()
                    state.retired.removeAll()
                }
                let cancelled = Self.pendingWrites.withLock { pending in
                    let values = Array(pending.values)
                    pending.removeAll()
                    return values
                }
                cancelled.forEach { $0.task.cancel() }
                let directory = rootDirectory ?? defaultDirectory
                guard let urls = cacheFiles(in: directory, extensions: ["json", "tool"]) else {
                    continuation.resume(returning: CleanupReport(attempted: 0, removed: 0, failed: 1))
                    return
                }
                continuation.resume(returning: removeFiles(urls))
            }
        }
    }

    @discardableResult
    func remove() async -> CleanupReport {
        await withCheckedContinuation { continuation in
            Self.queue.async {
                guard self.valid else {
                    continuation.resume(returning: .empty)
                    return
                }
                Self.publication.withLock { state in
                    state.sessionGenerations[self.scope.filename] = self.sessionGeneration &+ 1
                }
                let url = self.root.appendingPathComponent(self.scope.filename)
                Self.pendingWrites.withLock { $0.removeValue(forKey: url.path)?.task.cancel() }
                let targets = ([url] + Self.resultFiles(for: url, in: self.root)).filter { FileManager.default.fileExists(atPath: $0.path) }
                continuation.resume(returning: Self.removeFiles(targets))
            }
        }
    }

    static func statistics(rootDirectory: URL? = nil) async -> Statistics {
        await withCheckedContinuation { continuation in
            queue.async {
                let root = rootDirectory ?? defaultDirectory
                clean(root: root, policy: Policy())
                let entries = files(in: root)
                let bytes = (entries + resultFiles(in: root)).reduce(Int64(0)) { $0 + fileSize($1) }
                continuation.resume(returning: Statistics(entries: entries.count, bytes: bytes))
            }
        }
    }

    private var valid: Bool {
        Self.publication.withLock { state in
            generation == state.generation
                && !state.retired.contains(scope.namespace)
                && sessionGeneration == (state.sessionGenerations[scope.filename] ?? 0)
        }
    }

    private static var defaultDirectory: URL {
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = cache.appendingPathComponent("HermesNativeHistory-v1", isDirectory: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = dir
        try? mutable.setResourceValues(values)
        return dir
    }

    @discardableResult
    private static func writePending(key: String, token: UUID? = nil) -> WriteReport {
        let item = pendingWrites.withLock { pending -> PendingWrite? in
            if let token, pending[key]?.token != token { return nil }
            return pending.removeValue(forKey: key)
        }
        guard let item else { return .ok }
        item.task.cancel()
        let isCurrent = publication.withLock { state in
            item.generation == state.generation
                && !state.retired.contains(item.namespace)
                && item.sessionGeneration == (state.sessionGenerations[item.scope.filename] ?? 0)
        }
        guard isCurrent else {
            return .ok
        }
        guard item.record.sessionID == item.scope.sessionID else { return .ok }
        let manager = FileManager.default
        guard (try? manager.createDirectory(at: item.root, withIntermediateDirectories: true)) != nil else { return .failed(.diskWrite) }
        let url = item.root.appendingPathComponent(item.scope.filename)
        var messages = Array(item.record.messages.compactMap(Message.init).suffix(max(1, item.policy.maxMessages)))
        let budget = max(0, item.policy.maxEntryBytes - 1024)
        let messageCosts = messages.map { value in
            value.id.utf8.count + value.role.utf8.count + value.content.utf8.count
                + value.attachmentPaths.reduce(512) { $0 + $1.utf8.count }
        }
        var messageBytes = messageCosts.reduce(0, +)
        var removed = 0
        while messageBytes > budget && messages.count - removed > 1 {
            messageBytes -= messageCosts[removed]
            removed += 1
        }
        if removed > 0 { messages.removeFirst(removed) }
        guard messageBytes <= budget else {
            try? manager.removeItem(at: url)
            clean(root: item.root, policy: item.policy)
            return .failed(.sizeBudget)
        }
        let visible = Set(messages.map(\.id))
        let eligible = item.record.tools.filter { !$0.id.hasPrefix("stream-tool:") && ($0.afterMessageID == nil || visible.contains($0.afterMessageID!)) }
        let candidates = Array(eligible.suffix(max(0, item.policy.maxTools)))
        var tools: [Tool] = []
        var remaining = budget - messageBytes
        var omittedToolCount = max(0, eligible.count - candidates.count)
        for tool in candidates.reversed() {
            let identity = tool.id.utf8.count + tool.name.utf8.count
                + (tool.afterMessageID?.utf8.count ?? 0) + 512
            let argsBytes = tool.args.utf8.count
            let resultBytes = tool.result.utf8.count
            let fullCost = identity + argsBytes + resultBytes
            if fullCost <= remaining {
                tools.append(Tool(tool))
                remaining -= fullCost
            } else if identity <= remaining {
                let keepResult = resultBytes <= remaining - identity
                let keepArgs = argsBytes <= remaining - identity - (keepResult ? resultBytes : 0)
                tools.append(Tool(tool, omitResult: !keepResult, omitArgs: !keepArgs))
                remaining -= identity + (keepResult ? resultBytes : 0)
                    + (keepArgs ? argsBytes : 0)
            } else { omittedToolCount += 1 }
        }
        tools.reverse()
        var envelope = Envelope(version: 1, scope: item.scope, savedAt: item.record.savedAt,
                                messages: messages, tools: tools,
                                olderOffset: max(item.record.olderOffset, messages.first?.sourceIndex ?? 0),
                                omittedToolCount: omittedToolCount > 0 ? omittedToolCount : nil,
                                model: item.record.model, usage: item.record.usage.map(Usage.init))
        let encoder = JSONEncoder()
        guard var encoded = encode(envelope, using: encoder) else {
            try? manager.removeItem(at: url)
            clean(root: item.root, policy: item.policy)
            return .failed(.serialization)
        }
        while encoded.count > item.policy.maxEntryBytes && !envelope.tools.isEmpty {
            let idx = envelope.tools.indices.max {
                let a = envelope.tools[$0], b = envelope.tools[$1]
                return a.result.utf8.count + a.args.utf8.count
                    < b.result.utf8.count + b.args.utf8.count
            }!
            let candidate = envelope.tools[idx]
            if !candidate.result.isEmpty {
                envelope.tools[idx] = Tool(candidate.value, omitResult: true, resultFileID: candidate.resultFileID)
            } else if !candidate.args.isEmpty {
                envelope.tools[idx] = Tool(candidate.value, omitArgs: true)
            } else {
                envelope.tools.remove(at: idx)
                envelope.omittedToolCount = (envelope.omittedToolCount ?? 0) + 1
            }
            guard let next = encode(envelope, using: encoder) else {
                try? manager.removeItem(at: url)
                clean(root: item.root, policy: item.policy)
                return .failed(.serialization)
            }
            encoded = next
        }
        while encoded.count > item.policy.maxEntryBytes && messages.count > 1 {
            messages.removeFirst(max(1, messages.count / 4))
            envelope.messages = messages
            let remaining = Set(messages.map(\.id))
            envelope.tools.removeAll { $0.afterMessageID.map { !remaining.contains($0) } ?? false }
            envelope.olderOffset = max(item.record.olderOffset, messages.first?.sourceIndex ?? 0)
            guard let next = encode(envelope, using: encoder) else {
                try? manager.removeItem(at: url)
                clean(root: item.root, policy: item.policy)
                return .failed(.serialization)
            }
            encoded = next
        }
        guard encoded.count <= item.policy.maxEntryBytes else {
            try? manager.removeItem(at: url)
            clean(root: item.root, policy: item.policy)
            return .failed(.sizeBudget)
        }
        for index in envelope.tools.indices {
            let cached = envelope.tools[index]
            guard cached.result.isEmpty,
                  let missing = cached.omittedResultBytes, missing >= 1024 * 1024,
                  missing <= item.policy.maxResultFileBytes,
                  let source = candidates.first(where: { $0.id == cached.id &&
                      $0.result.utf8.count == missing && !$0.result.isEmpty }),
                  let fileID = writeResult(source.result, toolID: source.id,
                      scope: item.scope, root: item.root, policy: item.policy) else { continue }
            var proposal = envelope
            proposal.tools[index] = Tool(source, omitResult: true, omitArgs: cached.omittedArgsBytes != nil, resultFileID: fileID)
            if let candidateData = encode(proposal, using: encoder),
               candidateData.count <= item.policy.maxEntryBytes {
                envelope = proposal
                encoded = candidateData
            }
        }
        do {
            #if os(iOS)
            try encoded.write(to: url, options: [.atomic, .completeFileProtection])
            #else
            try encoded.write(to: url, options: .atomic)
            #endif
        } catch {
            try? manager.removeItem(at: url)
            diagnose("history cache write failed; entry dropped")
            clean(root: item.root, policy: item.policy)
            return .failed(.diskWrite)
        }
        try? manager.setAttributes([.modificationDate: item.record.savedAt], ofItemAtPath: url.path)
        var excluded = url
        var resources = URLResourceValues()
        resources.isExcludedFromBackup = true
        #if os(iOS)
        do {
            try excluded.setResourceValues(resources)
        } catch {
            try? manager.removeItem(at: url)
            diagnose("history cache backup exclusion failed; entry dropped")
            clean(root: item.root, policy: item.policy)
            return .failed(.backupProtection)
        }
        #else
        try? excluded.setResourceValues(resources)
        #endif
        let referenced = Set(envelope.tools.compactMap(\.resultFileID))
        for sidecar in resultFiles(for: url, in: item.root) {
            let identifier = sidecar.deletingPathExtension().lastPathComponent .split(separator: ".").last.map(String.init) ?? ""
            if !referenced.contains(identifier) { try? manager.removeItem(at: sidecar) }
        }
        clean(root: item.root, policy: item.policy)
        return .ok
    }

    private static func encode(_ envelope: Envelope, using encoder: JSONEncoder) -> Data? {
        do {
            return try encoder.encode(envelope)
        } catch {
            diagnose("history cache encode failed; entry dropped")
            return nil
        }
    }

    private static func diagnose(_ message: String) {
        _ = try? FileHandle.standardError.write(contentsOf: Data(("[HermesNative][history-cache] " + message + "\n").utf8))
    }

    private static func restoreResults(_ envelope: Envelope, root: URL, policy: Policy) -> ChatHistoryRecord {
        var record = envelope.value
        for (index, metadata) in envelope.tools.enumerated() {
            guard metadata.result.isEmpty, let omitted = metadata.omittedResultBytes,
                  omitted >= 1024 * 1024, omitted <= policy.maxResultFileBytes,
                  let identifier = metadata.resultFileID,
                  let restored = readResult(identifier: identifier, toolID: metadata.id, scope: envelope.scope, root: root, policy: policy),
                  restored.utf8.count == omitted else { continue }
            record.tools[index] = ChatTool(
                id: metadata.id, name: metadata.name, args: metadata.args,
                result: restored, done: metadata.done, isError: metadata.isError,
                afterMessageID: metadata.afterMessageID,
                uncachedResultBytes: nil, uncachedArgsBytes: metadata.omittedArgsBytes)
        }
        return record
    }

    private static func resultURL(root: URL, scope: Scope, identifier: String) -> URL {
        let stem = String(scope.filename.dropLast(5))
        return root.appendingPathComponent(stem + "." + identifier + ".tool")
    }

    private static func readResult(identifier: String, toolID: String, scope: Scope,
                                   root: URL, policy: Policy) -> String? {
        let hex = CharacterSet(charactersIn: "0123456789abcdef")
        guard identifier.count == 32,
              identifier.unicodeScalars.allSatisfy({ hex.contains($0) }) else { return nil }
        let url = resultURL(root: root, scope: scope, identifier: identifier)
        let size = fileSize(url)
        guard size > 0 && size <= Int64(policy.maxResultFileBytes + 16 * 1024),
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(ResultFile.self, from: data),
              file.scope == scope, file.toolID == toolID, file.fingerprint == identifier,
              file.result.utf8.count <= policy.maxResultFileBytes,
              ScopedKey.legacyDigest([scope.instanceID, scope.accountScope, scope.sessionID, toolID, file.result]) == identifier
        else { return nil }
        return file.result
    }

    private static func writeResult(_ result: String, toolID: String, scope: Scope,
                                    root: URL, policy: Policy) -> String? {
        let bytes = result.utf8.count
        guard bytes >= 1024 * 1024 && bytes <= policy.maxResultFileBytes else { return nil }
        let identifier = ScopedKey.legacyDigest([scope.instanceID, scope.accountScope, scope.sessionID, toolID, result])
        let url = resultURL(root: root, scope: scope, identifier: identifier)
        if readResult(identifier: identifier, toolID: toolID, scope: scope,
                      root: root, policy: policy) == result { return identifier }
        guard let data = try? JSONEncoder().encode(ResultFile(scope: scope, toolID: toolID, fingerprint: identifier, result: result)),
              data.count <= policy.maxResultFileBytes + 16 * 1024 else { return nil }
        do {
            #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            #else
            try data.write(to: url, options: .atomic)
            #endif
            var file = url
            var attributes = URLResourceValues()
            attributes.isExcludedFromBackup = true
            #if os(iOS)
            do { try file.setResourceValues(attributes) }
            catch { try? FileManager.default.removeItem(at: url); return nil }
            #else
            try? file.setResourceValues(attributes)
            #endif
            return identifier
        } catch {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }

    private static func resultFiles(in root: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]))?
            .filter { $0.pathExtension == "tool" } ?? []
    }

    private static func resultFiles(for transcript: URL, in root: URL) -> [URL] {
        let stem = transcript.deletingPathExtension().lastPathComponent + "."
        return resultFiles(in: root).filter { $0.lastPathComponent.hasPrefix(stem) }
    }

    private static func read(url: URL, policy: Policy) -> Envelope? {
        guard fileSize(url) > 0, fileSize(url) <= policy.maxEntryBytes,
              let data = try? Data(contentsOf: url),
              let value = try? JSONDecoder().decode(Envelope.self, from: data), value.version == 1,
              -value.savedAt.timeIntervalSinceNow <= policy.maxAge,
              value.olderOffset >= 0,
              value.messages.count <= max(1, policy.maxMessages), value.tools.count <= max(0, policy.maxTools),
              Set(value.messages.map(\.id)).count == value.messages.count,
              value.messages.allSatisfy({ !$0.id.isEmpty && $0.sourceIndex >= 0 && ["user", "assistant"].contains($0.role)
                  && !$0.id.hasPrefix("local-") && !$0.id.hasPrefix("streaming:") }) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return value
    }

    private static func clean(root: URL, policy: Policy) {
        let existing = files(in: root).compactMap { url -> (URL, Date, Int64)? in
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            let modified = attributes?[.modificationDate] as? Date ?? .distantPast
            guard size > 0, size <= policy.maxEntryBytes,
                  -modified.timeIntervalSinceNow <= policy.maxAge else {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            return (url, modified, size)
        }.sorted { $0.1 > $1.1 }
        var retained: Int64 = 0
        var count = 0
        for (url, _, size) in existing {
            if count >= policy.maxEntries || size > policy.maxTotalBytes - retained { try? FileManager.default.removeItem(at: url) }
            else { retained += size; count += 1 }
        }
        let liveStems = Set(files(in: root).map { $0.deletingPathExtension().lastPathComponent })
        let sidecars = resultFiles(in: root).compactMap { url -> (URL, Date, Int64)? in
            let stem = url.deletingPathExtension().lastPathComponent.split(separator: ".").first.map(String.init) ?? ""
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            let date = attributes?[.modificationDate] as? Date ?? .distantPast
            guard liveStems.contains(stem), size > 0,
                  size <= Int64(policy.maxResultFileBytes + 16 * 1024),
                  -date.timeIntervalSinceNow <= policy.maxAge else {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            return (url, date, size)
        }.sorted { $0.1 > $1.1 }
        for (url, _, size) in sidecars {
            if size > policy.maxTotalBytes - retained { try? FileManager.default.removeItem(at: url) }
            else { retained += size }
        }
    }

    private static func files(in root: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]))?
            .filter { $0.pathExtension == "json" } ?? []
    }

    private static func fileSize(_ url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

}

private extension ChatHistoryRecord {
    init(sessionID: String, messages: [ChatMessage], tools: [ChatTool], olderOffset: Int, model: String?, usage: ChatUsage?, savedAt: Date, uncachedToolCount: Int = 0) {
        self.sessionID = sessionID
        self.messages = messages; self.tools = tools; self.olderOffset = olderOffset
        self.model = model; self.usage = usage; self.savedAt = savedAt
        self.uncachedToolCount = uncachedToolCount
    }
}
