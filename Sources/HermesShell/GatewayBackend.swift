import Foundation
import CoreFoundation
#if canImport(Combine)
import Combine
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@MainActor
final class GatewayBackend: ObservableObject, NativeChatService, SessionDiscoveryService {
    let gatewayBaseURL: URL
    private let apiKey: String
    private let transport: GatewayTransport
    private let runStore: GatewayRunStore
    private let historyReader = GatewayHistoryReader()
    private let requests: GatewayRequests

    var supportsReasoningEffort: Bool { true }
    var carriesRunSubmissionIdentity: Bool { true }

    private let gatewayDataPath: String

    private var failedRunProbes: [String: Int] = [:]
    private var notFoundProbes: [String: Int] = [:]
    private var nextRunProbeAt: [String: TimeInterval] = [:]
    private static let maxFailedRunProbes = 5
    private var cachedRunRecoveryCapabilities: RunRecoveryCapabilities?
    private var cachedRunRecoveryCapabilitiesAt: TimeInterval?
    private static let runRecoveryCapabilityCacheLifetime: TimeInterval = 300

    init(gatewayBaseURL: URL, apiKey: String, gatewayDataPath: String = "",
         recoveryScope: String? = nil, transport: GatewayTransport? = nil,
         runStore: GatewayRunStore? = nil) {
        self.gatewayBaseURL = gatewayBaseURL
        self.apiKey = apiKey
        self.requests = GatewayRequests(baseURL: gatewayBaseURL, apiKey: apiKey)
        self.transport = transport ?? GatewayURLTransport()
        self.runStore = runStore ?? GatewayRunStore(scope: recoveryScope,
            protectedOutputRoot: LocalDataFileStore.defaultRoot)
        self.gatewayDataPath = gatewayDataPath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 传输

    private func perform(_ request: URLRequest) async throws -> Data {
        try await successfulResponse(request).data
    }

    private func successfulResponse(_ request: URLRequest) async throws -> (data: Data, statusCode: Int) {
        let (data, http) = try await transport.data(for: request)
        guard (200...299).contains(http.statusCode) else {
            let message = Self.errorMessage(from: data)
                ?? String(data: data, encoding: .utf8) ?? ""
            throw APIError.http(http.statusCode, message)
        }
        return (data, http.statusCode)
    }

    private static func errorMessage(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let error = root["error"] as? [String: Any] {
            return (error["message"] as? String) ?? (error["code"] as? String)
        }
        return root["error"] as? String
    }

    // MARK: - 认证

    func authStatus() async throws -> AuthStatus {
        var request = try requests.sessions(limit: 1)
        request.timeoutInterval = 15
        do {
            let (_, http) = try await transport.data(for: request)
            switch http.statusCode {
            case 200...299: return AuthStatus(authEnabled: true, loggedIn: true, passwordAuthEnabled: false)
            case 401, 403: return AuthStatus(authEnabled: true, loggedIn: false, passwordAuthEnabled: false)
            default: throw APIError.http(http.statusCode, "网关连通性检查失败")
            }
        } catch let error as URLError where error.code == .userAuthenticationRequired {
            return AuthStatus(authEnabled: true, loggedIn: false, passwordAuthEnabled: false)
        }
    }

    func requiresAuthentication(after error: Error) -> Bool {
        if case APIError.http(let code, _) = error { return code == 401 || code == 403 }
        return false
    }

    var attachmentBaseURL: URL { gatewayBaseURL }
    var attachmentAuthorization: AttachmentAuthorization { .bearer(apiKey) }
    var attachmentPreviewAuthorization: AttachmentAuthorization { attachmentAuthorization }

    func uploadAttachment(_ request: URLRequest,
                          onProgress: (@Sendable (AttachmentTransferProgress) -> Void)? = nil) async throws -> Data {
        guard let endpoint = request.url,
              let scheme = gatewayBaseURL.scheme?.lowercased(),
              endpoint.scheme?.lowercased() == scheme,
              endpoint.host?.lowercased() == gatewayBaseURL.host?.lowercased(),
              (endpoint.port ?? (scheme == "https" ? 443 : 80))
                  == (gatewayBaseURL.port ?? (scheme == "https" ? 443 : 80)),
              endpoint.path == gatewayBaseURL.appendingPathComponent("v1/files").path,
              endpoint.user == nil, endpoint.password == nil,
              endpoint.query == nil, endpoint.fragment == nil,
              request.httpMethod?.uppercased() == "POST",
              !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw APIError.http(400, "附件上传地址不属于当前 Gateway，已拒绝发送密钥")
        }
        var authorized = request
        authorized.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let (data, http) = try await transport.uploadData(for: authorized, onProgress: onProgress)
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 404 {
                throw APIError.http(501, "当前网关不支持上传附件。")
            }
            throw APIError.http(http.statusCode, Self.errorMessage(from: data) ?? "附件上传失败")
        }
        return data
    }

    func uploadOutboxAttachment(sessionID: String, name: String, mime: String, bytes: Data) async throws -> ChatAttachmentPayload {
        let multipart = try await Task.detached(priority: .userInitiated) {
            try AttachmentMultipart(sessionID: sessionID, filename: name, mime: mime, data: bytes)
        }.value
        try Task.checkCancellation()
        let request = try multipart.request(baseURL: gatewayBaseURL, authorization: attachmentAuthorization)
        return try ChatAttachmentPayload(uploaded: UploadedAttachment(data: await uploadAttachment(request, onProgress: nil)))
    }

    var capabilities: BackendCapabilities { .gateway }

    var runRecoveryUnavailable: Bool { runStore.persistenceFailed }

    // MARK: - 会话

    func sessions() async throws -> [SessionSummary] {
        let decoded = try await GatewaySessionReader.all(requests: requests, load: perform)
        let knownRuns = runStore.runIDs(for: decoded.map(\.sessionId))
        scheduleRunProbes(knownRuns: knownRuns)
        return decoded.map { row in
            var copy = row
            copy.isStreaming = knownRuns[row.sessionId] != nil
            return copy
        }
    }

    static let runsChanged = Notification.Name("Hermes.gatewayRunsChanged")
    private var runProbeTask: Task<Void, Never>?

    private func scheduleRunProbes(knownRuns: [String: String]) {
        guard runProbeTask == nil, !knownRuns.isEmpty else { return }
        let known = knownRuns.keys.sorted()
        runProbeTask = Task { [weak self] in
            guard let self else { return }
            defer { self.runProbeTask = nil }
            let before = self.runStore.runIDs(for: known)
            await withTaskGroup(of: Void.self) { group in
                var iterator = known.makeIterator()
                for _ in 0..<4 {
                    if let id = iterator.next() {
                        group.addTask { _ = try? await self.fetchSessionRunEvidence(sessionID: id) }
                    }
                }
                while await group.next() != nil {
                    if !Task.isCancelled, let id = iterator.next() {
                        group.addTask { _ = try? await self.fetchSessionRunEvidence(sessionID: id) }
                    }
                }
            }
            if before != self.runStore.runIDs(for: known) {
                NotificationCenter.default.post(name: Self.runsChanged, object: self)
            }
        }
    }
    func createSession(title: String?, model: String?) async throws -> String {
        let data = try await perform(try requests.createSession(title: title, model: model))
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let session = root["session"] as? [String: Any],
              let id = session["id"] as? String, !id.isEmpty else {
            throw APIError.badResponse
        }
        return id
    }

    func renameSession(sessionID: String, title: String) async throws {
        _ = try await perform(try requests.patchSession(sessionID: sessionID, title: title,
                                                       pinned: nil, archived: nil))
    }

    func setSessionPinned(sessionID: String, pinned: Bool) async throws {
        _ = try await perform(try requests.patchSession(sessionID: sessionID, title: nil,
                                                       pinned: pinned, archived: nil))
    }

    func setSessionArchived(sessionID: String, archived: Bool) async throws {
        if archived { throw APIError.http(501, "当前网关不提供归档列表，暂不能在 App 内归档；请在支持归档管理的终端操作。") }
        _ = try await perform(try requests.patchSession(sessionID: sessionID, title: nil,
                                                       pinned: nil, archived: archived))
    }

    func deleteSession(sessionID: String) async throws {
        _ = try await perform(try requests.deleteSession(sessionID: sessionID))
        runStore.discardTerminal(sessionID: sessionID)
        if let runID = runStore.runID(for: sessionID) {
            runStore.finish(runID: runID)
            clearFailedRunProbes(runID: runID)
        }
    }

    func forkSession(sessionID: String, keepCount: Int?) async throws -> String {
        guard keepCount == nil else {
            throw APIError.http(501, "当前网关只支持复制完整会话，不能从指定消息处分支。未创建分支，也未发送消息。")
        }
        let data = try await perform(try requests.fork(sessionID: sessionID, keepCount: nil))
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let session = root["session"] as? [String: Any],
              let id = session["id"] as? String, !id.isEmpty else {
            throw APIError.badResponse
        }
        return id
    }

    func setSessionModel(sessionID: String, model: String, provider: String?) async throws {
        _ = try await perform(try requests.setModel(sessionID: sessionID, model: model, provider: provider))
    }

    // MARK: - 聊天轮次

    func readHistoryPage(sessionID: String, before: Int?) async throws -> ChatSnapshot {
        let window = try await historyReader.read(sessionID: sessionID, before: before,
                                                   requests: requests, load: perform)
        return try GatewayDecode.snapshot(window.data, offset: window.offset,
                                          activeRunID: nil, requestedSessionID: sessionID,
                                          runStatusUnknown: true)
    }

    var separatesRunAndHistory: Bool { true }

    func verifiesServerFIFOAdmission() async -> Bool {
        do {
            guard let capabilities = try await admissionRunRecoveryCapabilities() else { return false }
            return capabilities.unknownResolutionSupported &&
                capabilities.idempotencySupported &&
                capabilities.durableStatusRetentionSeconds != nil
        } catch {
            return false
        }
    }

    func history(sessionID: String, before: Int?) async throws -> ChatSnapshot {
        let run = try await fetchSessionRunEvidence(sessionID: sessionID)
        let page = try await readHistoryPage(sessionID: sessionID, before: before)
        return try ChatSnapshot(page: page, run: run)
    }

    private static let liveRunStatuses: Set<String> = [
        "queued", "started", "running", "waiting_for_approval",
        "waiting_for_clarification", "stopping"
    ]

    private func verifyUnresolvedRun(sessionID: String, runID: String) async throws -> ActiveRunProbe {
        do {
            let data = try await perform(requests.runStatus(runID: runID))
            guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  root["run_id"] as? String == runID,
                  root["session_id"] as? String == sessionID,
                  let status = root["status"] as? String else { return .unresolved }
            if let terminal = RunTerminalStatus(rawValue: status) {
                return runStore.recordTerminal(runID: runID, sessionID: sessionID, outcome: terminal,
                                               output: Self.terminalOutput(from: root))
                    ? .terminal(terminal) : .unknown
            }
            switch status {
            case _ where Self.liveRunStatuses.contains(status):
                clearFailedRunProbes(runID: runID)
                return .unresolved
            case "unknown" where Self.canonicalUnknown(root):
                return .unknown
            default:
                return .unresolved
            }
        } catch let error as APIError {
            if case .http(let code, _) = error, code == 401 || code == 403 { throw error }
            return .unresolved
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .unresolved
        }
    }

    func restoreAcceptedRunIdentity(sessionID: String, runID: String) {
        runStore.restoreAcceptedRunIdentity(sessionID: sessionID, runID: runID)
    }

    func wasMissingRunReleased(sessionID: String, runID: String) -> Bool {
        runStore.wasUserReleased(sessionID: sessionID, runID: runID)
    }

    func wasHistorySettled(sessionID: String, runID: String) -> Bool {
        runStore.wasHistorySettled(sessionID: sessionID, runID: runID)
    }

    func canSettleHistoryContent(sessionID: String, runID: String) -> Bool {
        runStore.canSettleHistoryContent(sessionID: sessionID, runID: runID)
    }

    func confirmsMissingRunForHistorySettlement(sessionID: String, runID: String) async throws -> Bool {
        guard runStore.canSettleHistoryContent(sessionID: sessionID, runID: runID) else { return false }
        do {
            _ = try await perform(requests.runStatus(runID: runID))
            return false
        } catch APIError.http(404, _) {
            try Task.checkCancellation()
            return runStore.canSettleHistoryContent(sessionID: sessionID, runID: runID)
        }
    }

    func restoreHistorySettlement(_ proof: HistoryContentSettlement,
                                  sessionID: String, runID: String) -> Bool {
        guard runStore.restoreHistorySettlement(proof, sessionID: sessionID, runID: runID) else {
            return false
        }
        clearFailedRunProbes(runID: runID)
        return true
    }

    func settleHistoryContent(sessionID: String, runID: String,
                              proof: HistoryContentSettlement) -> Bool {
        guard runStore.settleHistoryContent(sessionID: sessionID, runID: runID, proof: proof) else {
            return false
        }
        clearFailedRunProbes(runID: runID)
        return true
    }

    func releaseMissingRunAfterUserConfirmation(sessionID: String, runID: String) async throws -> Bool {
        guard runStore.canReleaseMissingRun(sessionID: sessionID, runID: runID) else { return false }
        do {
            let data = try await perform(requests.runStatus(runID: runID))
            try Task.checkCancellation()
            guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  root["run_id"] as? String == runID,
                  root["session_id"] as? String == sessionID,
                  let status = root["status"] as? String,
                  RunTerminalStatus(rawValue: status) != nil,
                  runStore.releaseMissingRun(sessionID: sessionID, runID: runID) else { return false }
            clearFailedRunProbes(runID: runID)
            return true
        } catch let error as APIError {
            guard case .http(let code, _) = error, code == 404 else { throw error }
            try Task.checkCancellation()
            guard runStore.releaseMissingRun(sessionID: sessionID, runID: runID) else { return false }
            clearFailedRunProbes(runID: runID)
            return true
        }
    }

    func restoreVerifiedRunTerminal(sessionID: String, runID: String, outcome: RunTerminalStatus) {
        guard runStore.runID(for: sessionID) == runID ||
              runStore.unresolvedRunID(for: sessionID) == runID else { return }
        if runStore.recordTerminal(runID: runID, sessionID: sessionID, outcome: outcome) {
            clearFailedRunProbes(runID: runID)
        }
    }

    func runTerminalOutput(sessionID: String, runID: String) -> String? {
        runStore.terminalOutput(sessionID: sessionID, runID: runID)
    }

    func retireTerminalOutput(sessionID: String, runID: String) {
        runStore.retireTerminalOutput(sessionID: sessionID, runID: runID)
    }

    func verifiedTerminalOutcome(sessionID: String, runID: String) -> RunTerminalStatus? {
        runStore.terminalOutcome(sessionID: sessionID, runID: runID)
    }

    func settledTerminalRunID(sessionID: String) -> String? {
        runStore.settledRunID(sessionID: sessionID)
    }

    func probeActiveRun(sessionID: String, runID: String) async throws -> ActiveRunProbe {
        if runStore.wasUserReleased(sessionID: sessionID, runID: runID) ||
            runStore.wasHistorySettled(sessionID: sessionID, runID: runID) {
            return .unknown
        }
        if let terminal = runStore.terminalOutcome(sessionID: sessionID, runID: runID) {
            return .terminal(terminal)
        }
        if runStore.unresolvedRunID(for: sessionID) == runID {
            if let retryAt = nextRunProbeAt[runID], Date().timeIntervalSince1970 < retryAt {
                return .unresolved
            }
            let result = try await verifyUnresolvedRun(sessionID: sessionID, runID: runID)
            if case .terminal = result { clearFailedRunProbes(runID: runID) }
            else { nextRunProbeAt[runID] = Date().timeIntervalSince1970 + 20 }
            return result
        }
        let now = Date().timeIntervalSince1970
        if let retryAt = nextRunProbeAt[runID], now < retryAt {
            return .unknown
        }
        let data: Data
        do {
            data = try await perform(requests.runStatus(runID: runID))
        } catch let error as APIError {
            if case .http(let code, _) = error {
                if code == 401 || code == 403 { throw error }
                if code == 404 {
                    return recordRunNotFound(runID: runID, sessionID: sessionID)
                        ? .unresolved : .unknown
                }
            }
            return recordProbeFailure(runID: runID)
        } catch {
            if error is CancellationError { throw error }
            return recordProbeFailure(runID: runID)
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              root["run_id"] as? String == runID,
              let status = root["status"] as? String,
              let returnedSessionID = root["session_id"] as? String,
              returnedSessionID == sessionID else {
            return recordProbeFailure(runID: runID)
        }
        guard !runStore.wasUserReleased(sessionID: sessionID, runID: runID),
              !runStore.wasHistorySettled(sessionID: sessionID, runID: runID) else {
            return .unknown
        }
        if runStore.unresolvedRunID(for: sessionID) == runID {
            return .unresolved
        }
        if let settled = runStore.terminalOutcome(sessionID: sessionID, runID: runID) {
            return .terminal(settled)
        }
        switch status {
        case "unknown" where Self.canonicalUnknown(root):
            clearFailedRunProbes(runID: runID)
            return .unknown
        case _ where Self.liveRunStatuses.contains(status):
            clearFailedRunProbes(runID: runID)
            if runStore.runID(for: sessionID) == nil {
                runStore.remember(runID: runID, sessionID: sessionID)
            } else if runStore.runID(for: sessionID) != runID {
                return .unknown
            }
            return .alive
        case "completed", "failed", "cancelled", "interrupted":
            clearFailedRunProbes(runID: runID)
            let output = Self.terminalOutput(from: root)
            guard let terminal = RunTerminalStatus(rawValue: status),
                  runStore.recordTerminal(runID: runID, sessionID: sessionID,
                                          outcome: terminal, output: output) else { return .unknown }
            return .terminal(terminal)
        default:
            return recordProbeFailure(runID: runID)
        }
    }

    func runRecoveryCapabilities() async throws -> RunRecoveryCapabilities? {
        try await loadRunRecoveryCapabilities(useCache: false)
    }

    private func admissionRunRecoveryCapabilities() async throws -> RunRecoveryCapabilities? {
        try await loadRunRecoveryCapabilities(useCache: true)
    }

    private func loadRunRecoveryCapabilities(useCache: Bool) async throws -> RunRecoveryCapabilities? {
        let now = ProcessInfo.processInfo.systemUptime
        if useCache, let cachedRunRecoveryCapabilitiesAt,
           now - cachedRunRecoveryCapabilitiesAt < Self.runRecoveryCapabilityCacheLifetime {
            return cachedRunRecoveryCapabilities
        }
        struct Endpoint: Decodable {
            let method: String
            let path: String
        }
        struct Idempotency: Decodable {
            let supported: Bool
            let durable: Bool
            let retention_seconds: Int
        }
        struct Features: Decodable {
            let runs_idempotency: Idempotency?
            let run_unknown_resolution: Bool?
            enum CodingKeys: String, CodingKey { case runs_idempotency, run_unknown_resolution }
            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                runs_idempotency = try? fields.decode(Idempotency.self, forKey: .runs_idempotency)
                run_unknown_resolution = try? fields.decode(Bool.self, forKey: .run_unknown_resolution)
            }
        }
        struct Document: Decodable {
            let features: Features
            let endpoints: [String: Endpoint]
        }
        do {
            let data = try await perform(requests.advertisedCapabilities())
            try Task.checkCancellation()
            guard let doc = try? JSONDecoder().decode(Document.self, from: data) else {
                cachedRunRecoveryCapabilities = nil
                cachedRunRecoveryCapabilitiesAt = now
                return nil
            }
            func route(_ name: String, _ method: String, _ path: String) -> Bool {
                doc.endpoints[name]?.method == method && doc.endpoints[name]?.path == path
            }
            let feature = doc.features.runs_idempotency
            let supported = feature?.supported == true &&
                route("runs", "POST", "/v1/runs") &&
                route("run_status", "GET", "/v1/runs/{run_id}")
            let retention = supported && feature?.durable == true &&
                (feature?.retention_seconds ?? 0) > 0 ? feature?.retention_seconds : nil
            let capabilities = RunRecoveryCapabilities(idempotencySupported: supported,
                durableStatusRetentionSeconds: retention,
                unknownResolutionSupported: doc.features.run_unknown_resolution == true &&
                    route("run_unknown_resolution", "POST", "/v1/runs/{run_id}/resolve-unknown"))
            cachedRunRecoveryCapabilities = capabilities
            cachedRunRecoveryCapabilitiesAt = now
            return capabilities
        } catch let error as APIError {
            if case .http(let code, _) = error, code == 404 || code == 501 {
                cachedRunRecoveryCapabilities = nil
                cachedRunRecoveryCapabilitiesAt = now
                return nil
            }
            cachedRunRecoveryCapabilitiesAt = nil
            cachedRunRecoveryCapabilities = nil
            throw error
        } catch {
            cachedRunRecoveryCapabilitiesAt = nil
            cachedRunRecoveryCapabilities = nil
            throw error
        }
    }

    func unknownRunResolutionOffer(sessionID: String, runID: String) async throws -> UnknownRunResolutionOffer? {
        guard runStore.ownsUnknownResolutionCandidate(sessionID: sessionID, runID: runID) else { return nil }
        struct Status: Decodable {
            let run_id: String
            let session_id: String
            let status: String
            let admission_id: String?
            let execution_generation: Int?
        }
        do {
            guard try await runRecoveryCapabilities()?.unknownResolutionSupported == true,
                  runStore.ownsUnknownResolutionCandidate(sessionID: sessionID, runID: runID) else { return nil }
            try Task.checkCancellation()
            let statusData = try await perform(requests.runStatus(runID: runID))
            try Task.checkCancellation()
            guard let status = try? JSONDecoder().decode(Status.self, from: statusData),
                  status.run_id == runID, status.session_id == sessionID, status.status == "unknown",
                  let admission = status.admission_id,
                  !admission.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let generation = status.execution_generation, generation >= 0,
                  runStore.ownsUnknownResolutionCandidate(sessionID: sessionID, runID: runID) else { return nil }
            return UnknownRunResolutionOffer(sessionID: sessionID, runID: runID,
                admissionID: admission, executionGeneration: generation)
        } catch let error as APIError {
            if case .http(let code, _) = error, code == 404 { return nil }
            throw error
        }
    }

    func resolveUnknownRun(_ offer: UnknownRunResolutionOffer) async throws -> ActiveRunProbe {
        guard try await unknownRunResolutionOffer(sessionID: offer.sessionID, runID: offer.runID) == offer,
              runStore.ownsUnknownResolutionCandidate(sessionID: offer.sessionID, runID: offer.runID) else { return .unknown }
        try Task.checkCancellation()
        _ = try await perform(requests.resolveUnknownRun(runID: offer.runID,
            admissionID: offer.admissionID, executionGeneration: offer.executionGeneration))
        try Task.checkCancellation()
        let data = try await perform(requests.runStatus(runID: offer.runID))
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              root["run_id"] as? String == offer.runID,
              root["session_id"] as? String == offer.sessionID,
              root["admission_id"] as? String == offer.admissionID,
              let status = root["status"] as? String,
              let outcome = RunTerminalStatus(rawValue: status),
              runStore.ownsUnknownResolutionCandidate(sessionID: offer.sessionID, runID: offer.runID),
              runStore.recordTerminal(runID: offer.runID, sessionID: offer.sessionID, outcome: outcome,
                                      output: Self.terminalOutput(from: root)) else { return .unknown }
        clearFailedRunProbes(runID: offer.runID)
        return .terminal(outcome)
    }

    func fetchSessionRunEvidence(sessionID: String) async throws -> SessionRunEvidence {
        if runStore.settledHistoryRunID(sessionID: sessionID) != nil {
            return SessionRunEvidence(sessionID: sessionID, evidence: .absent, pendingControls: nil,
                serverStatus: "history-settled")
        }
        guard let runID = runStore.runID(for: sessionID) else {
            guard let unresolvedID = runStore.unresolvedRunID(for: sessionID) else {
                return SessionRunEvidence(sessionID: sessionID, evidence: .absent, pendingControls: nil)
            }
            if let terminal = runStore.terminalOutcome(sessionID: sessionID, runID: unresolvedID),
               runStore.recordTerminal(runID: unresolvedID, sessionID: sessionID, outcome: terminal) {
                return SessionRunEvidence(sessionID: sessionID, evidence: .absent, pendingControls: nil)
            }
            if let retryAt = nextRunProbeAt[unresolvedID], Date().timeIntervalSince1970 < retryAt {
                return SessionRunEvidence(sessionID: sessionID, evidence: .unknown, pendingControls: nil,
                    unavailableRunID: unresolvedID)
            }
            let proof = try await verifyUnresolvedRun(sessionID: sessionID, runID: unresolvedID)
            if case .terminal = proof, runStore.runID(for: sessionID) == nil,
               runStore.unresolvedRunID(for: sessionID) == nil {
                clearFailedRunProbes(runID: unresolvedID)
                return SessionRunEvidence(sessionID: sessionID, evidence: .absent, pendingControls: nil)
            }
            if proof == .alive {
                return SessionRunEvidence(sessionID: sessionID, evidence: .active(unresolvedID),
                    pendingControls: nil, serverStatus: "running")
            }
            nextRunProbeAt[unresolvedID] = Date().timeIntervalSince1970 + 20
            return SessionRunEvidence(sessionID: sessionID, evidence: .unknown, pendingControls: nil,
                unavailableRunID: runStore.unresolvedRunID(for: sessionID))
        }
        if let retryAt = nextRunProbeAt[runID],
           Date().timeIntervalSince1970 < retryAt {
            return SessionRunEvidence(sessionID: sessionID, evidence: .unknown, pendingControls: nil,
                unavailableRunID: runID)
        }
        let data: Data
        do {
            data = try await perform(requests.runStatus(runID: runID))
        } catch let error as APIError {
            if case .http(let code, _) = error {
                if code == 401 || code == 403 { throw error }
                if code == 404 {
                    _ = recordRunNotFound(runID: runID, sessionID: sessionID)
                    return SessionRunEvidence(sessionID: sessionID, evidence: .unknown, pendingControls: nil,
                        unavailableRunID: runID)
                }
            }
            _ = recordProbeFailure(runID: runID)
            return SessionRunEvidence(sessionID: sessionID, evidence: .unknown, pendingControls: nil,
                unavailableRunID: runID)
        } catch let error as CancellationError {
            throw error
        } catch {
            _ = recordProbeFailure(runID: runID)
            return SessionRunEvidence(sessionID: sessionID, evidence: .unknown, pendingControls: nil,
                unavailableRunID: runID)
        }
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              root["run_id"] as? String == runID,
              root["session_id"] as? String == sessionID,
              let status = root["status"] as? String else {
            _ = recordProbeFailure(runID: runID)
            return SessionRunEvidence(sessionID: sessionID, evidence: .unknown, pendingControls: nil,
                unavailableRunID: runID)
        }
        guard runStore.runID(for: sessionID) == runID else {
            return SessionRunEvidence(sessionID: sessionID, evidence: .unknown, pendingControls: nil,
                unavailableRunID: runID)
        }
        let pendingControls = GatewayDecode.pendingControlSnapshot(from: root)
        switch status {
        case "unknown" where Self.canonicalUnknown(root):
            clearFailedRunProbes(runID: runID)
            return SessionRunEvidence(sessionID: sessionID, evidence: .unknown, pendingControls: nil,
                unavailableRunID: runID, serverStatus: status)
        case _ where Self.liveRunStatuses.contains(status):
            clearFailedRunProbes(runID: runID)
            let controls = pendingControls ?? (
                status == "waiting_for_approval" || status == "waiting_for_clarification"
                    ? GatewayPendingControlSnapshot(frames: [], hasIncompleteControl: true)
                    : nil)
            return SessionRunEvidence(sessionID: sessionID, evidence: .active(runID), pendingControls: controls, serverStatus: status)
        case "completed", "failed", "cancelled", "interrupted":
            clearFailedRunProbes(runID: runID)
            guard let terminal = RunTerminalStatus(rawValue: status),
                  runStore.recordTerminal(runID: runID, sessionID: sessionID, outcome: terminal,
                                          output: Self.terminalOutput(from: root)) else {
                return SessionRunEvidence(sessionID: sessionID, evidence: .unknown, pendingControls: nil,
                    unavailableRunID: runID)
            }
            return SessionRunEvidence(sessionID: sessionID, evidence: .absent, pendingControls: nil, serverStatus: status)
        default:
            _ = recordProbeFailure(runID: runID)
            return SessionRunEvidence(sessionID: sessionID, evidence: .unknown, pendingControls: nil,
                unavailableRunID: runID)
        }
    }

    private static func terminalOutput(from root: [String: Any]) -> String? {
        guard let output = root["output"] as? String, !output.isEmpty else { return nil }
        return output
    }

    private static func canonicalUnknown(_ root: [String: Any]) -> Bool {
        guard let admission = root["admission_id"] as? String,
              !admission.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let generation = root["execution_generation"] as? Int, generation >= 0 else { return false }
        return true
    }

    private func clearFailedRunProbes(runID: String) {
        notFoundProbes.removeValue(forKey: runID)
        failedRunProbes.removeValue(forKey: runID)
        nextRunProbeAt.removeValue(forKey: runID)
    }

    private func recordRunNotFound(runID: String, sessionID: String) -> Bool {
        let attempts = min(3, (notFoundProbes[runID] ?? 0) + 1)
        notFoundProbes[runID] = attempts
        guard attempts >= 3,
              runStore.markUnresolved(runID: runID, sessionID: sessionID) else { return false }
        clearFailedRunProbes(runID: runID)
        return true
    }

    private func recordProbeFailure(runID: String) -> ActiveRunProbe {
        let failures = min(32, (failedRunProbes[runID] ?? 0) + 1)
        failedRunProbes[runID] = failures
        if failures >= Self.maxFailedRunProbes {
            let exponent = min(5, failures - Self.maxFailedRunProbes)
            nextRunProbeAt[runID] = Date().timeIntervalSince1970
                + Double(min(60, 2 << exponent))
        }
        return .unknown
    }

    func startNativeTurn(sessionID: String, text: String) async throws -> String {
        try await startNativeTurn(sessionID: sessionID, text: text, attachments: [])
    }

    func startNativeTurn(sessionID: String, text: String,
                         attachments: [ChatAttachmentPayload]) async throws -> String {
        try await startNativeTurn(sessionID: sessionID, text: text,
                                  attachments: attachments, reasoningEffort: nil)
    }

    func startNativeTurn(sessionID: String, text: String,
                         attachments: [ChatAttachmentPayload],
                         reasoningEffort: String?) async throws -> String {
        try await startNativeTurn(sessionID: sessionID, text: text, attachments: attachments,
                                  reasoningEffort: reasoningEffort, submissionKey: RunSubmissionIdentity.make())
    }

    func startNativeTurn(sessionID: String, text: String,
                         attachments: [ChatAttachmentPayload], reasoningEffort: String?,
                         submissionKey: String?) async throws -> String {
        let body = inputText(text: text, attachments: attachments)
        let response = try await successfulResponse(try requests.startRun(
            sessionID: sessionID, text: body, model: nil, provider: nil,
            reasoningEffort: reasoningEffort, submissionKey: submissionKey ?? RunSubmissionIdentity.make()))
        let receipt = try decodeAcceptedRun(response, sessionID: sessionID)
        indexAcceptedRun(receipt.runID, sessionID: sessionID)
        return receipt.runID
    }

    func startAdmittedNativeTurn(sessionID: String, text: String,
        attachments: [ChatAttachmentPayload], reasoningEffort: String?,
        submissionKey: String?, replayingSince: Double? = nil,
        isCurrent: @MainActor () -> Bool) async throws -> AdmittedRunReceipt {
        guard let result = try await submitAdmittedRequest(sessionID: sessionID, text: text,
            attachments: attachments, reasoningEffort: reasoningEffort,
            submissionKey: submissionKey, requireFIFO: false, replayingSince: replayingSince,
            isCurrent: isCurrent) else {
            throw NativeChatServiceError.submissionIdentityUnsupported
        }
        return result
    }

    func enqueueAdmittedNativeTurn(sessionID: String, text: String,
        attachments: [ChatAttachmentPayload], reasoningEffort: String?,
        submissionKey: String, isCurrent: @MainActor () -> Bool) async throws -> String? {
        try await submitAdmittedRequest(sessionID: sessionID, text: text,
            attachments: attachments, reasoningEffort: reasoningEffort,
            submissionKey: submissionKey, requireFIFO: true, isCurrent: isCurrent)?.runID
    }

    private func submitAdmittedRequest(sessionID: String, text: String,
        attachments: [ChatAttachmentPayload], reasoningEffort: String?,
        submissionKey: String?, requireFIFO: Bool, replayingSince: Double? = nil,
        isCurrent: @MainActor () -> Bool) async throws -> AdmittedRunReceipt? {
        guard let key = submissionKey, RunSubmissionIdentity.valid(key) else {
            throw NativeChatServiceError.submissionIdentityUnsupported
        }
        let before: RunRecoveryCapabilities?
        if let replayingSince {
            guard attachments.allSatisfy({
                !$0.path.contains(GatewayAttachmentPaths.webuiMarker)
            }) else { throw NativeChatServiceError.replayUnavailable }
            before = try await runRecoveryCapabilities()
            let age = Date().timeIntervalSince1970 - replayingSince
            guard let before, before.idempotencySupported,
                  let retention = before.durableStatusRetentionSeconds,
                  age >= 0, age + 300 < Double(retention) else {
                throw NativeChatServiceError.replayUnavailable
            }
        } else if requireFIFO {
            before = try? await admissionRunRecoveryCapabilities()
        } else {
            before = nil
        }
        if requireFIFO {
            guard let before, before.unknownResolutionSupported,
                  before.idempotencySupported,
                  before.durableStatusRetentionSeconds != nil else { return nil }
        }
        guard isCurrent(), !Task.isCancelled else {
            if requireFIFO { return nil }
            throw CancellationError()
        }
        let request = try requests.startRun(sessionID: sessionID,
            text: inputText(text: text, attachments: attachments),
            model: nil, provider: nil, reasoningEffort: reasoningEffort, submissionKey: key)
        let started = ProcessInfo.processInfo.systemUptime
        let response: (data: Data, statusCode: Int)
        do {
            response = try await successfulResponse(request)
        } catch {
            let originalFailure = error
            guard replayingSince == nil, isCurrent(), !Task.isCancelled,
                  Self.canReplayIdempotentSubmission(after: error),
                  let capabilities = try? await runRecoveryCapabilities(),
                  capabilities.idempotencySupported,
                  let retention = capabilities.durableStatusRetentionSeconds else {
                throw originalFailure
            }
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            guard elapsed >= 0, elapsed + 300 < Double(retention),
                  isCurrent(), !Task.isCancelled else {
                throw originalFailure
            }
            response = try await successfulResponse(request)
        }
        let receipt = try decodeAcceptedRun(response, sessionID: sessionID)
        if !requireFIFO {
            indexAcceptedRun(receipt.runID, sessionID: sessionID)
        }
        return receipt
    }

    func adoptServerQueuedRunIdentity(sessionID: String, runID: String) -> Bool {
        guard !runID.isEmpty, !runStore.wasUserReleased(sessionID: sessionID, runID: runID),
              runStore.runID(for: sessionID).map({ $0 == runID }) ?? true,
              runStore.unresolvedRunID(for: sessionID).map({ $0 == runID }) ?? true else { return false }
        if runStore.runID(for: sessionID) == runID ||
            runStore.terminalOutcome(sessionID: sessionID, runID: runID) != nil { return true }
        runStore.remember(runID: runID, sessionID: sessionID)
        return !runRecoveryUnavailable && runStore.runID(for: sessionID) == runID
    }

    func definitivelyRefusedSubmission(after error: Error) -> Bool {
        guard case APIError.http(let status, _) = error else { return false }
        return status == 400 || status == 401 || status == 403 || status == 404 ||
            status == 409 || status == 413 || status == 422 || status == 429
    }

    private func decodeAcceptedRun(_ response: (data: Data, statusCode: Int),
                                   sessionID: String) throws -> AdmittedRunReceipt {
        guard let root = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any],
              let runID = root["run_id"] as? String,
              !runID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw APIError.badResponse
        }
        if let returnedSession = root["session_id"] {
            guard returnedSession as? String == sessionID else { throw APIError.badResponse }
            return AdmittedRunReceipt(runID: runID)
        }
        guard let status = root["status"] as? String else { throw APIError.badResponse }
        switch response.statusCode {
        case 202 where Self.liveRunStatuses.contains(status) || status == "unknown" ||
                       RunTerminalStatus(rawValue: status) != nil:
            break
        case 200 where status == "started":
            guard let replayed = root["replayed"] as? NSNumber,
                  CFGetTypeID(replayed) == CFBooleanGetTypeID() else { throw APIError.badResponse }
        default:
            throw APIError.badResponse
        }
        return AdmittedRunReceipt(runID: runID, sessionVerified: false)
    }

    private static func canReplayIdempotentSubmission(after error: Error) -> Bool {
        if error is CancellationError { return false }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost, .notConnectedToInternet,
                 .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                 .secureConnectionFailed, .cannotLoadFromNetwork:
                return true
            default:
                return false
            }
        }
        guard let apiError = error as? APIError else { return false }
        switch apiError {
        case .badResponse:
            return true
        case .http(let status, _):
            return status == 408 || status == 425 || status == 429 || (500...599).contains(status)
        }
    }

    private func indexAcceptedRun(_ runID: String, sessionID: String) {
        runStore.restoreAcceptedRunIdentity(sessionID: sessionID, runID: runID)
        clearFailedRunProbes(runID: runID)
    }

    private func inputText(text: String, attachments: [ChatAttachmentPayload]) -> String {
        guard !attachments.isEmpty else { return text }
        let lines = attachments.map { attachment -> String in
            let path = GatewayAttachmentPaths.rewrite(attachment.path, gatewayDataPath: gatewayDataPath)
            return "[file: \(attachment.name) (\(path))]"
        }
            .joined(separator: "\n")
        let head = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return head.isEmpty ? lines : "\(head)\n\n\(lines)"
    }

    func stopNativeTurn(streamID: String) async throws {
        defer { clearFailedRunProbes(runID: streamID) }
        do {
            _ = try await perform(try requests.stopRun(runID: streamID))
        } catch let error as APIError {
            if case .http(let code, _) = error, code == 404 || code == 409 {
                throw ChatStopHTTPError.rejected(code)
            }
            throw error
        }
    }

    func steerNativeTurn(sessionID: String, text: String) async throws -> String? {
        guard let runID = runStore.runID(for: sessionID), !runID.isEmpty else {
            return "not_running"
        }
        do {
            _ = try await perform(try requests.steerRun(runID: runID, text: text))
            return nil
        } catch let error as APIError {
            if case .http(409, _) = error { return "not_running" }
            throw error
        }
    }

    func steerAdmittedNativeTurn(sessionID: String, runID: String,
                                 text: String) async throws -> AdmittedSteerResult {
        guard runStore.runID(for: sessionID) == runID else { return .refused }
        let request = try requests.steerRun(runID: runID, text: text)
        let (data, response) = try await transport.data(for: request)
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if response.statusCode == 409,
           let detail = root?["error"] as? [String: Any],
           let code = detail["code"] as? String,
           ["run_not_accepting_steer", "steer_not_accepted"].contains(code) {
            return .refused
        }
        guard (200...299).contains(response.statusCode) else {
            throw APIError.http(response.statusCode, "补充指令提交失败")
        }
        guard root?["run_id"] as? String == runID,
              root?["accepted"] as? Bool == true else { throw APIError.badResponse }
        return .accepted
    }

    func approveNativeTurn(runID: String, choice: String, requestID: String,
                           executionGeneration: Int) async throws -> String? {
        do {
            _ = try await perform(try requests.approveRun(
                runID: runID, choice: choice, requestID: requestID,
                executionGeneration: executionGeneration))
            return nil
        } catch let error as APIError {
            if case .http(let code, _) = error {
                if code == 409 { return "not_pending" }
                if code == 400 { return "rejected" }
            }
            throw error
        }
    }

    func clarifyNativeTurn(runID: String, answer: String, requestID: String,
                           executionGeneration: Int) async throws -> String? {
        do {
            _ = try await perform(try requests.clarifyRun(
                runID: runID, answer: answer, requestID: requestID,
                executionGeneration: executionGeneration))
            return nil
        } catch let error as APIError {
            if case .http(let code, _) = error {
                if code == 409 { return "not_pending" }
                if code == 400 { return "rejected" }
            }
            throw error
        }
    }

    func streamNativeTurn(streamID: String, lastEventID: String?,
                          onFrame: (SSEFrame) async throws -> Bool) async throws {
        let request = try requests.runEvents(runID: streamID, lastEventID: lastEventID)
        let terminalRawNames: Set<String> = [
            "run.completed", "run.cancelled", "run.interrupted", "run.failed"
        ]
        let ownerSessionID = runStore.sessionID(owning: streamID)
        try await transport.events(for: request) { frame in
            let decoded = GatewayEventMap.transportFrame(frame)
            if let runID = decoded.runID, runID != streamID { return false }
            if let sessionID = decoded.sessionID {
                guard let ownerSessionID, sessionID == ownerSessionID else { return false }
            }
            let rawName = decoded.rawName
            let mapped = decoded.mapped
            for item in mapped {
                if terminalRawNames.contains(rawName),
                   let outcome = RunTerminalEvidence.outcome(of: item),
                   let sessionID = self.runStore.sessionID(owning: streamID),
                   sessionID == ownerSessionID,
                   self.runStore.recordTerminal(runID: streamID, sessionID: sessionID, outcome: outcome,
                                               output: decoded.terminalOutput) {
                    self.clearFailedRunProbes(runID: streamID)
                }
                if try await onFrame(item) { return true }
            }
            if mapped.isEmpty, terminalRawNames.contains(rawName) || rawName == "error" {
                let synthetic = SSEFrame(event: "apperror",
                    data: #"{"message":"Invalid terminal event; status requires verification"}"#,
                    id: nil)
                if try await onFrame(synthetic) { return true }
            }
            return false
        }
    }

    // MARK: - Gateway model catalog

    func availableModels() async throws -> ModelCatalog {
        let data = try await perform(requests.modelOptions())
        guard GatewayModelCatalog.hasUsableModels(data) else {
            throw APIError.http(501, "网关未提供可用的模型目录。")
        }
        return try GatewayModelCatalog.options(data)
    }

    // MARK: - 搜索与归档（本地实现）


    func searchSessions(query: String) async throws -> SessionSearchResponse {
        let all = try await sessions()
        let rows = GatewaySessionFilter.search(all, query: query)
        let hits = rows.map {
            SessionSearchHit(session: $0, matchType: "local",
                             preview: GatewaySessionFilter.snippet(for: $0, query: query))
        }
        return SessionSearchResponse(hits: hits)
    }

    func archivedSessions(offset: Int, limit: Int) async throws -> ArchivedSessionPage {
        throw APIError.http(501, "当前网关没有归档列表接口，不能将空结果当作没有归档；请在支持归档管理的终端查看。")
    }
}
