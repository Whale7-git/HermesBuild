import Foundation
import Synchronization
#if canImport(Combine)
import Combine
#endif

enum UnifiedBrowserScrollEvent {
    case interacting, decelerating, idle
}

struct UnifiedBrowserScrollOwnership {
    private(set) var userOwnsScroll = false
    private(set) var deferredReconcile = false

    mutating func receive(_ event: UnifiedBrowserScrollEvent) -> Bool {
        switch event {
        case .interacting:
            userOwnsScroll = true
            return false
        case .decelerating:
            return false
        case .idle:
            let flush = userOwnsScroll && deferredReconcile
            userOwnsScroll = false
            deferredReconcile = false
            return flush
        }
    }

    mutating func datasetChanged() -> Bool {
        guard userOwnsScroll else { return true }
        deferredReconcile = true
        return false
    }

    mutating func reset() {
        userOwnsScroll = false
        deferredReconcile = false
    }
}

enum UnifiedBrowserScrollPolicy {
    static func onFailedSource(_ anchor: String,
                               failures: Set<UnifiedSessionIdentity>) -> Bool {
        failures.contains { anchor.hasPrefix($0.recordIDPrefix) }
    }

    static func shouldCapture(userOwnsScroll: Bool, id: String?,
                              available: [String]) -> Bool {
        guard userOwnsScroll, let id else { return false }
        return available.contains(id)
    }

    static func reconcile(anchor: String?, index: Int, available: [String], resolved: Bool,
                          failedSources: Set<UnifiedSessionIdentity> = [],
                          retainedSourceIDs: Set<String> = []) -> String? {
        guard let anchor else { return nil }
        if available.contains(anchor) { return anchor }
        guard resolved, !onFailedSource(anchor, failures: failedSources),
              !retainedSourceIDs.contains(anchor) else { return anchor }
        guard !available.isEmpty else { return nil }
        return available[min(max(0, index), available.count - 1)]
    }
}

struct UnifiedSessionIdentity: Hashable, Sendable {
    let instanceID: UUID
    let endpointIdentity: String
    let accountScope: String

    var recordIDPrefix: String {
        [instanceID.uuidString, endpointIdentity, accountScope].map { "\($0.utf8.count):\($0)" }.joined()
    }

    func matches(instanceID: UUID, endpointIdentity: String, accountScope: String) -> Bool {
        self.instanceID == instanceID && self.endpointIdentity == endpointIdentity && self.accountScope == accountScope
    }
}

struct UnifiedSessionRecord: Identifiable {
    let identity: UnifiedSessionIdentity
    let instanceName: String
    let session: SessionSummary
    let excerpt: String?
    let matchedFullBody: Bool

    var id: String { identity.recordIDPrefix + "\(session.sessionId.utf8.count):\(session.sessionId)" }
}

struct UnifiedSessionSource: Sendable {
    let identity: UnifiedSessionIdentity
    let instanceName: String
    let cached: [SessionSummary]?
    let load: @MainActor @Sendable () async throws -> [SessionSummary]
    let searchFullBody: (@MainActor @Sendable (String) async throws -> [SessionSearchHit])?
    var cachedAt: Date? = nil
}

@MainActor
final class UnifiedSessionModel: ObservableObject {
    @Published private(set) var records: [UnifiedSessionRecord] = []
    @Published private(set) var failures: [UnifiedSessionIdentity: String] = [:]
    @Published private(set) var loading: Set<UnifiedSessionIdentity> = []
    @Published private(set) var hasResolvedSnapshot = false

    private struct RequestKey: Equatable {
        let identities: [UnifiedSessionIdentity]
        let query: String
    }

    private struct CacheKey: Hashable {
        let identity: UnifiedSessionIdentity
        let query: String
    }

    private struct Outcome: Sendable {
        let identity: UnifiedSessionIdentity
        let records: [UnifiedSessionRecord]?
        let list: [SessionSummary]?
        let error: String?
    }

    private final class OutcomeGate: Sendable {
        private struct State: Sendable {
            var continuation: CheckedContinuation<Outcome, Never>?
            var resolved: Outcome?
            var request: Task<Void, Never>?
            var timer: Task<Void, Never>?
        }

        let identity: UnifiedSessionIdentity
        private let state = Mutex(State())

        init(identity: UnifiedSessionIdentity) { self.identity = identity }

        func install(_ continuation: CheckedContinuation<Outcome, Never>) {
            let resolved = state.withLock { state -> Outcome? in
                if let resolved = state.resolved {
                    return resolved
                }
                state.continuation = continuation
                return nil
            }
            if let resolved {
                continuation.resume(returning: resolved)
            }
        }

        func trackRequest(_ task: Task<Void, Never>) {
            let previous = state.withLock { state -> Task<Void, Never>? in
                let previous = state.request
                state.request = task
                return previous
            }
            previous?.cancel()
        }

        func trackTimer(_ task: Task<Void, Never>) {
            let previous = state.withLock { state -> Task<Void, Never>? in
                let previous = state.timer
                state.timer = task
                return previous
            }
            previous?.cancel()
        }

        func finish(_ outcome: Outcome) {
            let completion = state.withLock { state -> (CheckedContinuation<Outcome, Never>?, Task<Void, Never>?, Task<Void, Never>?) in
                guard state.resolved == nil else { return (nil, nil, nil) }
                state.resolved = outcome
                let pendingRequest = state.request
                let pendingTimer = state.timer
                state.request = nil
                state.timer = nil
                let pending = state.continuation
                state.continuation = nil
                return (pending, pendingRequest, pendingTimer)
            }
            completion.1?.cancel()
            completion.2?.cancel()
            completion.0?.resume(returning: outcome)
        }
    }

    private let hostTimeoutNanoseconds: UInt64
    private let cacheLifetime: TimeInterval = 300
    private let maxCachedQueries = 8
    private var cachedKey: RequestKey?
    private var lastSuccess: [CacheKey: Date] = [:]
    private var cachedResults: [CacheKey: [UnifiedSessionRecord]] = [:]
    private var generation = UUID()
    private var requestKey: RequestKey?
    private var task: Task<Void, Never>?
    private var pendingSources: [UnifiedSessionSource] = []
    private var scheduledIdentities: Set<UnifiedSessionIdentity> = []
    private var retries: [UnifiedSessionIdentity: Task<Void, Never>] = [:]
    private var lastLists: [UnifiedSessionIdentity: [SessionSummary]] = [:]
    private var sections: [UnifiedSessionIdentity: [UnifiedSessionRecord]] = [:]

    init(hostTimeoutNanoseconds: UInt64 = 20_000_000_000) {
        self.hostTimeoutNanoseconds = max(1_000_000, hostTimeoutNanoseconds)
    }

    func cancel() {
        generation = UUID(); task?.cancel(); retries.values.forEach { $0.cancel() }
        task = nil; pendingSources = []; scheduledIdentities = []; retries.removeAll()
        requestKey = nil; loading = []
    }

    @discardableResult
    func refreshIfNeeded(sources: [UnifiedSessionSource], query: String,
                         now: Date = Date(), maxAge: TimeInterval? = nil) -> Task<Void, Never>? {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = RequestKey(identities: sources.map(\.identity), query: query)
        if cachedKey != key {
            cancel()
            sections = [:]
            cachedKey = key
            pruneCaches(to: Set(key.identities), lists: false)
            for source in sources {
                let cacheKey = CacheKey(identity: source.identity, query: query)
                if let cached = cachedResults[cacheKey] {
                    sections[source.identity] = cached
                } else if let rows = lastLists[source.identity] ?? source.cached {
                    sections[source.identity] = Self.localRows(source, messages: rows, query: query)
                    if query.isEmpty, let at = source.cachedAt, lastSuccess[cacheKey] == nil {
                        lastSuccess[cacheKey] = at
                    }
                }
            }
            publish()
        }
        hasResolvedSnapshot = sources.contains {
            lastSuccess[CacheKey(identity: $0.identity, query: query)] != nil
        }
        let stale = Set(sources.filter { source in
            guard let at = lastSuccess[CacheKey(identity: source.identity, query: query)],
                  now.timeIntervalSince(at) >= 0,
                  now.timeIntervalSince(at) < min(cacheLifetime, maxAge ?? cacheLifetime)
            else { return true }
            return false
        }.map(\.identity))
        return stale.isEmpty ? nil : start(sources: sources, query: query, only: stale)
    }

    @discardableResult
    func start(sources: [UnifiedSessionSource], query: String,
               only: Set<UnifiedSessionIdentity>? = nil) -> Task<Void, Never> {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = RequestKey(identities: sources.map(\.identity), query: query)
        let targets = sources.filter { only?.contains($0.identity) ?? true }
        if requestKey == key, let task {
            let additions = targets.filter { !scheduledIdentities.contains($0.identity) }
            if !additions.isEmpty {
                pendingSources.append(contentsOf: additions)
                scheduledIdentities.formUnion(additions.map(\.identity))
                loading.formUnion(additions.map(\.identity))
                additions.forEach { failures.removeValue(forKey: $0.identity) }
            }
            return task
        }

        let sameScope = cachedKey == key
        cancel()
        requestKey = key
        cachedKey = key
        let ticket = generation
        pruneCaches(to: Set(key.identities), lists: true)
        if only == nil { failures = [:] }
        else { targets.forEach { failures.removeValue(forKey: $0.identity) } }
        if !sameScope {
            sections = [:]
            for source in sources {
                if let rows = lastLists[source.identity] ?? source.cached {
                    sections[source.identity] = Self.localRows(source, messages: rows, query: query)
                }
            }
            publish()
        }
        loading = Set(targets.map(\.identity))
        scheduledIdentities = Set(targets.map(\.identity))
        pendingSources = targets
        let running = Task { [weak self] in
            guard let self else { return }
            await withTaskGroup(of: Outcome.self) { group in
                for _ in 0..<min(3, self.pendingSources.count) {
                    let source = self.pendingSources.removeFirst()
                    let timeout = self.hostTimeoutNanoseconds
                    group.addTask {
                        await Self.loadOutcome(source, query: query,
                                               timeout: timeout)
                    }
                }
                while let result = await group.next() {
                    guard !Task.isCancelled, self.generation == ticket else {
                        group.cancelAll()
                        break
                    }
                    self.accept(result, query: query)
                    if !self.pendingSources.isEmpty {
                        let source = self.pendingSources.removeFirst()
                        let timeout = self.hostTimeoutNanoseconds
                        group.addTask {
                            await Self.loadOutcome(source, query: query,
                                                   timeout: timeout)
                        }
                    }
                }
            }
            if self.generation == ticket {
                self.task = nil
                self.pendingSources = []
                self.scheduledIdentities = []
            }
        }
        task = running
        return running
    }

    func lastSuccessfulListRefresh(for identity: UnifiedSessionIdentity) -> Date? {
        lastSuccess[CacheKey(identity: identity, query: "")]
    }
    func waitForRefresh() async { await task?.value }

    func adoptActiveList(identity: UnifiedSessionIdentity, instanceName: String,
                         rows: [SessionSummary], refreshedAt: Date?) {
        guard cachedKey?.query == "", cachedKey?.identities.contains(identity) == true,
              !loading.contains(identity) else { return }
        let previous = lastLists[identity]
        if let refreshedAt {
            let key = CacheKey(identity: identity, query: "")
            if lastSuccess[key].map({ $0 < refreshedAt }) ?? true { lastSuccess[key] = refreshedAt }
        }
        guard previous != rows else { return }
        lastLists[identity] = rows
        let local = rows.map {
            UnifiedSessionRecord(identity: identity, instanceName: instanceName,
                session: $0, excerpt: $0.preview, matchedFullBody: false)
        }
        sections[identity] = local
        cachedResults[CacheKey(identity: identity, query: "")] = local
        hasResolvedSnapshot = true
        publish()
    }

    func retry(source: UnifiedSessionSource, query: String) async {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let key = cachedKey, key.query == query,
              key.identities.contains(source.identity) else { return }
        if loading.contains(source.identity) {
            if let retry = retries[source.identity] { await retry.value }
            else { await task?.value }
            return
        }
        let ticket = generation
        loading.insert(source.identity)
        failures.removeValue(forKey: source.identity)
        let timeout = hostTimeoutNanoseconds
        let run = Task { [weak self] in
            let result = await Self.loadOutcome(source, query: query, timeout: timeout)
            guard let self, self.generation == ticket, !Task.isCancelled else { return }
            self.accept(result, query: query)
        }
        retries[source.identity] = run
        await run.value
        if generation == ticket { retries.removeValue(forKey: source.identity) }
    }

    nonisolated private static func loadOutcome(_ source: UnifiedSessionSource,
                                                query: String, timeout: UInt64) async -> Outcome {
        let gate = OutcomeGate(identity: source.identity)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
                gate.install(continuation)
                gate.trackRequest(Task { @MainActor in
                    do {
                        try Task.checkCancellation()
                        if !query.isEmpty, let search = source.searchFullBody {
                            let rows = try await search(query).map {
                                UnifiedSessionRecord(identity: source.identity,
                                    instanceName: source.instanceName, session: $0.session,
                                    excerpt: $0.preview ?? $0.session.preview,
                                    matchedFullBody: $0.matchType == "content")
                            }
                            gate.finish(Outcome(identity: source.identity,
                                records: rows, list: nil, error: nil))
                        } else {
                            let messages = try await source.load()
                            gate.finish(Outcome(identity: source.identity,
                                records: makeRecords(source.identity, source.instanceName,
                                    rows: messages, query: query, fullBody: false),
                                list: messages, error: nil))
                        }
                    } catch {
                        gate.finish(Outcome(identity: source.identity, records: nil, list: nil,
                            error: "会话加载失败，请检查连接后重试。"))
                    }
                })
                gate.trackTimer(Task { @MainActor in
                    do { try await Task.sleep(nanoseconds: timeout) } catch { return }
                    gate.finish(Outcome(identity: source.identity, records: nil, list: nil,
                        error: "会话加载超时，请重试。"))
                })
            }
        } onCancel: {
            gate.finish(Outcome(identity: source.identity, records: nil, list: nil,
                error: CancellationError().localizedDescription))
        }
    }

    private func accept(_ outcome: Outcome, query: String) {
        loading.remove(outcome.identity)
        if let rows = outcome.records {
            sections[outcome.identity] = rows
            if let list = outcome.list { lastLists[outcome.identity] = list }
            let key = CacheKey(identity: outcome.identity, query: query)
            lastSuccess[key] = Date()
            cachedResults[key] = rows
            trimCachedQueries()
            hasResolvedSnapshot = true
            failures.removeValue(forKey: outcome.identity)
        } else {
            failures[outcome.identity] = outcome.error ?? "连接失败"
        }
        publish()
    }

    private func pruneCaches(to live: Set<UnifiedSessionIdentity>, lists: Bool) {
        if lists { lastLists = lastLists.filter { live.contains($0.key) } }
        lastSuccess = lastSuccess.filter { live.contains($0.key.identity) }
        cachedResults = cachedResults.filter { live.contains($0.key.identity) }
    }

    private func trimCachedQueries() {
        let newest = Dictionary(grouping: lastSuccess, by: { $0.key.query })
            .mapValues { values in values.map(\.value).max() ?? .distantPast }
        let keep = Set(newest.sorted { $0.value > $1.value }
            .prefix(maxCachedQueries).map(\.key))
        lastSuccess = lastSuccess.filter { keep.contains($0.key.query) }
        cachedResults = cachedResults.filter { keep.contains($0.key.query) }
    }

    private static func localRows(_ source: UnifiedSessionSource, messages: [SessionSummary],
                                  query: String) -> [UnifiedSessionRecord] {
        makeRecords(source.identity, source.instanceName, rows: messages, query: query, fullBody: false)
    }

    private static func makeRecords(_ identity: UnifiedSessionIdentity, _ instanceName: String,
                                    rows: [SessionSummary], query: String,
                                    fullBody: Bool) -> [UnifiedSessionRecord] {
        rows.filter { session in
            guard session.archived != true else { return false }
            return query.isEmpty || session.displayTitle.localizedStandardContains(query) ||
                (session.preview?.localizedStandardContains(query) ?? false)
        }.map { UnifiedSessionRecord(identity: identity, instanceName: instanceName,
            session: $0, excerpt: $0.preview, matchedFullBody: fullBody) }
    }

    private func publish() {
        records = sections.values.flatMap { $0 }.sorted { lhs, rhs in
            let left = lhs.session.updatedDate?.timeIntervalSince1970 ?? 0
            let right = rhs.session.updatedDate?.timeIntervalSince1970 ?? 0
            if left != right { return left > right }
            if lhs.instanceName != rhs.instanceName { return lhs.instanceName < rhs.instanceName }
            return lhs.id < rhs.id
        }
    }
}
