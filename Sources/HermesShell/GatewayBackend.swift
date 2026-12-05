import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif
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
    private let gatewayDataPath: String

    var supportsReasoningEffort: Bool { true }
    var carriesRunSubmissionIdentity: Bool { true }
    var attachmentBaseURL: URL { gatewayBaseURL }
    var attachmentAuthorization: AttachmentAuthorization { .bearer(apiKey) }
    var attachmentPreviewAuthorization: AttachmentAuthorization { attachmentAuthorization }
    var capabilities: BackendCapabilities { .gateway }
    var runRecoveryUnavailable: Bool { runStore.persistenceFailed }
    var separatesRunAndHistory: Bool { true }
    static let runsChanged = Notification.Name("Hermes.gatewayRunsChanged")

    private var failedRunProbes: [String: Int] = [:]
    private var notFoundProbes: [String: Int] = [:]
    private var nextRunProbeAt: [String: TimeInterval] = [:]
    private var runProbeTask: Task<Void, Never>?
    private var writableSessionIDs: Set<String> = []
    private static let maxFailedRunProbes = 5
    private static let liveRunStatuses: Set<String> = [
        "queued", "started", "running", "waiting_for_approval",
        "waiting_for_clarification", "stopping",
    ]

    private enum RunStatusLookup {
        case document(RunStatusDocument), notFound, unavailable
    }

    private struct RunStatusDocument {
        let root: [String: Any]
        let status: String
        let admissionID: String?
        let executionGeneration: Int?

        init?(data: Data, runID: String, sessionID: String) {
            guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  root["run_id"] as? String == runID,
                  root["session_id"] as? String == sessionID,
                  let status = root["status"] as? String else { return nil }
            self.root = root
            self.status = status
            admissionID = root["admission_id"] as? String
            executionGeneration = root["execution_generation"] as? Int
        }

        var terminalOutcome: RunTerminalStatus? { RunTerminalStatus(rawValue: status) }
        var pendingControls: GatewayPendingControlSnapshot? {
            GatewayDecode.pendingControlSnapshot(from: root)
        }
        var terminalOutput: String? {
            (root["output"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        var isCanonicalUnknown: Bool {
            guard let admissionID, !admissionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let executionGeneration, executionGeneration >= 0 else { return false }
            return true
        }
    }

    init(gatewayBaseURL: URL, apiKey: String, gatewayDataPath: String = "",
         recoveryScope: String? = nil, transport: GatewayTransport? = nil,
         runStore: GatewayRunStore? = nil) {
        self.gatewayBaseURL = gatewayBaseURL
        self.apiKey = apiKey
        requests = GatewayRequests(baseURL: gatewayBaseURL, apiKey: apiKey)
        self.transport = transport ?? GatewayURLTransport()
        self.runStore = runStore ?? GatewayRunStore(scope: recoveryScope,
            protectedOutputRoot: LocalDataFileStore.defaultRoot)
        self.gatewayDataPath = gatewayDataPath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        try await successfulResponse(request).data
    }

    private func successfulResponse(_ request: URLRequest) async throws -> (data: Data, statusCode: Int) {
        let (data, http) = try await transport.data(for: request)
        guard (200...299).contains(http.statusCode) else {
            let structured = Self.errorDetails(from: data)
            throw APIError.serverHTTP(
                status: http.statusCode,
                code: structured?.code,
                message: structured?.message
                    ?? String(data: data, encoding: .utf8)
                    ?? "")
        }
        return (data, http.statusCode)
    }

    private static func errorDetails(from data: Data) -> (code: String?, message: String)? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let error = root["error"] as? [String: Any] {
            let code = (error["code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = (error["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if code?.isEmpty != false, message?.isEmpty != false { return nil }
            return (code?.isEmpty == true ? nil : code,
                    message?.isEmpty == true ? (code ?? "") : (message ?? code ?? ""))
        }
        if let message = root["error"] as? String,
           !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (nil, message)
        }
        return nil
    }

    func authStatus() async throws -> AuthStatus {
        var request = try requests.sessions(limit: 1)
        request.timeoutInterval = 15
        do {
            let (_, http) = try await transport.data(for: request)
            switch http.statusCode {
            case 200...299:
                return AuthStatus(authEnabled: true, loggedIn: true, passwordAuthEnabled: false)
            case 401, 403:
                return AuthStatus(authEnabled: true, loggedIn: false, passwordAuthEnabled: false)
            default:
                throw APIError.http(http.statusCode, "网关连通性检查失败")
            }
        } catch let error as URLError where error.code == .userAuthenticationRequired {
            return AuthStatus(authEnabled: true, loggedIn: false, passwordAuthEnabled: false)
        }
    }

    func requiresAuthentication(after error: Error) -> Bool {
        if let error = error as? APIError, let status = error.httpStatusHint {
            return status == 401 || status == 403
        }
        return false
    }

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
            if http.statusCode == 404 { throw APIError.http(501, "当前网关不支持上传附件。") }
            let structured = Self.errorDetails(from: data)
            throw APIError.serverHTTP(status: http.statusCode,
                code: structured?.code,
                message: structured?.message ?? "附件上传失败")
        }
        return data
    }

    func uploadOutboxAttachment(sessionID: String, name: String, mime: String,
                                bytes: Data) async throws -> ChatAttachmentPayload {
        let multipart = try await Task.detached(priority: .userInitiated) {
            try AttachmentMultipart(sessionID: sessionID, filename: name, mime: mime, data: bytes)
        }.value
        try Task.checkCancellation()
        let request = try multipart.request(baseURL: gatewayBaseURL, authorization: attachmentAuthorization)
        return try ChatAttachmentPayload(uploaded: UploadedAttachment(
            data: await uploadAttachment(request, onProgress: nil)))
    }

    func sessions() async throws -> [SessionSummary] {
        let decoded = try await GatewaySessionReader.all(requests: requests, load: perform)
        let knownRuns = runStore.runIDs(for: decoded.map(\.sessionId))
        scheduleRunProbes(knownRuns: knownRuns)
        return decoded.map { row in
            var row = row
            row.isStreaming = knownRuns[row.sessionId] != nil
            return row
        }
    }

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
        try decodeSessionID(await perform(requests.createSession(title: title, model: model)))
    }

    func renameSession(sessionID: String, title: String) async throws {
        _ = try await perform(requests.patchSession(
            sessionID: sessionID, title: title, pinned: nil, archived: nil))
    }

    func setSessionPinned(sessionID: String, pinned: Bool) async throws {
        _ = try await perform(requests.patchSession(
            sessionID: sessionID, title: nil, pinned: pinned, archived: nil))
    }

    func setSessionArchived(sessionID: String, archived: Bool) async throws {
        if archived {
            throw APIError.http(501, "当前网关不提供归档列表，暂不能在 App 内归档；请在支持归档管理的终端操作。")
        }
        _ = try await perform(requests.patchSession(
            sessionID: sessionID, title: nil, pinned: nil, archived: archived))
    }

    func deleteSession(sessionID: String) async throws {
        _ = try await perform(requests.deleteSession(sessionID: sessionID))
        runStore.forgetSession(sessionID: sessionID)
    }

    func forkSession(sessionID: String, keepCount: Int?) async throws -> String {
        guard keepCount == nil else {
            throw APIError.http(501, "当前网关只支持复制完整会话，不能从指定消息处分支。未创建分支，也未发送消息。")
        }
        return try decodeSessionID(await perform(requests.fork(sessionID: sessionID, keepCount: nil)))
    }

    func writableSessionFork(for sessionID: String) async throws -> String? {
        if writableSessionIDs.contains(sessionID) { return nil }
        let session: [String: Any]
        do {
            session = try await sessionDocument(sessionID: sessionID)
        } catch let error as APIError {
            if error.httpStatusHint == 404 || error.httpStatusHint == 501 {
                return nil
            }
            throw error
        }
        guard let source = session["source"] as? String else { return nil }
        if ["api_server", "bot_room"].contains(source) {
            writableSessionIDs.insert(sessionID)
            return nil
        }
        let forkID = try await forkSession(sessionID: sessionID, keepCount: nil)
        let fork = try await sessionDocument(sessionID: forkID)
        guard fork["source"] as? String == "api_server" else {
            throw APIError.serverHTTP(
                status: 502,
                code: "fork_authority_missing",
                message: "分支已创建，但网关没有把它标记为可写的 API 会话。")
        }
        writableSessionIDs.insert(forkID)
        return forkID
    }

    private func sessionDocument(sessionID: String) async throws -> [String: Any] {
        let data = try await perform(requests.session(sessionID: sessionID))
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let session = root["session"] as? [String: Any],
              session["id"] as? String == sessionID else {
            throw APIError.badResponse
        }
        return session
    }

    private func decodeSessionID(_ data: Data) throws -> String {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let session = root["session"] as? [String: Any],
              let id = session["id"] as? String, !id.isEmpty else { throw APIError.badResponse }
        return id
    }

    func setSessionModel(sessionID: String, model: String, provider: String?) async throws {
        _ = try await perform(requests.setModel(
            sessionID: sessionID, model: model, provider: provider))
    }

    func readHistoryPage(sessionID: String, before: Int?) async throws -> ChatSnapshot {
        let window = try await historyReader.read(sessionID: sessionID, before: before,
                                                  requests: requests, load: perform)
        return try GatewayDecode.snapshot(window.data, offset: window.offset,
            requestedSessionID: sessionID, runStatusUnknown: true)
    }

    func verifiesServerFIFOAdmission() async -> Bool {
        guard carriesRunSubmissionIdentity, separatesRunAndHistory,
              let capabilities = try? await runRecoveryCapabilities()
        else { return false }
        return capabilities.idempotencySupported
            && capabilities.durableStatusRetentionSeconds != nil
    }

    func history(sessionID: String, before: Int?) async throws -> ChatSnapshot {
        let run = try await fetchSessionRunEvidence(sessionID: sessionID)
        let page = try await readHistoryPage(sessionID: sessionID, before: before)
        return try ChatSnapshot(page: page, run: run)
    }

    private func lookupRunStatus(sessionID: String, runID: String) async throws -> RunStatusLookup {
        let data: Data
        do {
            data = try await perform(requests.runStatus(runID: runID))
        } catch let error as APIError {
            if let code = error.httpStatusHint {
                if code == 401 || code == 403 { throw error }
                if code == 404 { return .notFound }
            }
            return .unavailable
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .unavailable
        }
        guard let document = RunStatusDocument(data: data, runID: runID, sessionID: sessionID) else {
            return .unavailable
        }
        return .document(document)
    }

    private func applyRunStatus(_ document: RunStatusDocument, sessionID: String, runID: String,
                                adoptingLiveRun: Bool,
                                includeControls: Bool) -> (ActiveRunProbe, SessionRunEvidence) {
        if document.status == "unknown", document.isCanonicalUnknown {
            clearFailedRunProbes(runID: runID)
            return (.unknown, Self.evidence(sessionID, .unknown,
                runID: runID, status: document.status))
        }
        if Self.liveRunStatuses.contains(document.status) {
            clearFailedRunProbes(runID: runID)
            if adoptingLiveRun {
                if runStore.runID(for: sessionID) == nil {
                    runStore.remember(runID: runID, sessionID: sessionID)
                } else if runStore.runID(for: sessionID) != runID {
                    return (.unknown, Self.evidence(sessionID, .unknown,
                        runID: runID, status: document.status))
                }
            }
            let controls = includeControls
                ? document.pendingControls ?? (
                    document.status == "waiting_for_approval" ||
                    document.status == "waiting_for_clarification"
                        ? GatewayPendingControlSnapshot(frames: [], hasIncompleteControl: true) : nil)
                : nil
            return (adoptingLiveRun ? .alive : .unresolved,
                Self.evidence(sessionID, .active(runID), controls: controls, status: document.status))
        }
        if ["completed", "failed", "cancelled", "interrupted"].contains(document.status) {
            clearFailedRunProbes(runID: runID)
            guard let terminal = document.terminalOutcome,
                  runStore.recordTerminal(runID: runID, sessionID: sessionID,
                                          outcome: terminal, output: document.terminalOutput) else {
                return (.unknown, Self.evidence(sessionID, .unknown, runID: runID))
            }
            return (.terminal(terminal), Self.evidence(sessionID, .absent, status: document.status))
        }
        _ = recordProbeFailure(runID: runID)
        return (.unknown, Self.evidence(sessionID, .unknown, runID: runID))
    }

    private func verifyUnresolvedRun(sessionID: String, runID: String) async throws -> ActiveRunProbe {
        guard case .document(let document) = try await lookupRunStatus(
            sessionID: sessionID, runID: runID) else { return .unresolved }
        if let terminal = document.terminalOutcome {
            return runStore.recordTerminal(runID: runID, sessionID: sessionID, outcome: terminal,
                output: document.terminalOutput) ? .terminal(terminal) : .unknown
        }
        if Self.liveRunStatuses.contains(document.status) {
            clearFailedRunProbes(runID: runID)
            return .unresolved
        }
        return document.status == "unknown" && document.isCanonicalUnknown ? .unknown : .unresolved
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
        } catch let error as APIError where error.httpStatusHint == 404 {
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
        guard runStore.settleHistoryContent(
            sessionID: sessionID, runID: runID, proof: proof) else { return false }
        clearFailedRunProbes(runID: runID)
        return true
    }

    func releaseMissingRunAfterUserConfirmation(sessionID: String, runID: String) async throws -> Bool {
        guard runStore.canReleaseMissingRun(sessionID: sessionID, runID: runID) else { return false }
        do {
            let data = try await perform(requests.runStatus(runID: runID))
            try Task.checkCancellation()
            guard let document = RunStatusDocument(data: data, runID: runID, sessionID: sessionID),
                  document.terminalOutcome != nil,
                  runStore.releaseMissingRun(sessionID: sessionID, runID: runID) else { return false }
        } catch let error as APIError {
            guard error.httpStatusHint == 404 else { throw error }
            try Task.checkCancellation()
            guard runStore.releaseMissingRun(sessionID: sessionID, runID: runID) else { return false }
        }
        clearFailedRunProbes(runID: runID)
        return true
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
            runStore.wasHistorySettled(sessionID: sessionID, runID: runID) { return .unknown }
        if let terminal = runStore.terminalOutcome(sessionID: sessionID, runID: runID) {
            return .terminal(terminal)
        }
        if runStore.unresolvedRunID(for: sessionID) == runID {
            if let retryAt = nextRunProbeAt[runID], Date().timeIntervalSince1970 < retryAt {
                return .unresolved
            }
            let result = try await verifyUnresolvedRun(sessionID: sessionID, runID: runID)
            if case .terminal = result {
                clearFailedRunProbes(runID: runID)
            } else {
                nextRunProbeAt[runID] = Date().timeIntervalSince1970 + 20
            }
            return result
        }
        if let retryAt = nextRunProbeAt[runID], Date().timeIntervalSince1970 < retryAt {
            return .unknown
        }
        let document: RunStatusDocument
        switch try await lookupRunStatus(sessionID: sessionID, runID: runID) {
        case .notFound:
            return recordRunNotFound(runID: runID, sessionID: sessionID) ? .unresolved : .unknown
        case .unavailable:
            return recordProbeFailure(runID: runID)
        case .document(let value):
            document = value
        }
        guard !runStore.wasUserReleased(sessionID: sessionID, runID: runID),
              !runStore.wasHistorySettled(sessionID: sessionID, runID: runID) else { return .unknown }
        if runStore.unresolvedRunID(for: sessionID) == runID { return .unresolved }
        if let settled = runStore.terminalOutcome(sessionID: sessionID, runID: runID) {
            return .terminal(settled)
        }
        return applyRunStatus(document, sessionID: sessionID, runID: runID,
            adoptingLiveRun: true, includeControls: false).0
    }

    func runRecoveryCapabilities() async throws -> RunRecoveryCapabilities? {
        try await loadRunRecoveryCapabilities()
    }

    private func loadRunRecoveryCapabilities() async throws -> RunRecoveryCapabilities? {
        struct Endpoint: Decodable { let method: String; let path: String }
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
        struct Document: Decodable { let features: Features; let endpoints: [String: Endpoint] }
        do {
            let data = try await perform(requests.advertisedCapabilities())
            try Task.checkCancellation()
            guard let document = try? JSONDecoder().decode(Document.self, from: data) else {
                return nil
            }
            func route(_ name: String, _ method: String, _ path: String) -> Bool {
                document.endpoints[name]?.method == method && document.endpoints[name]?.path == path
            }
            let feature = document.features.runs_idempotency
            let supported = feature?.supported == true &&
                route("runs", "POST", "/v1/runs") &&
                route("run_status", "GET", "/v1/runs/{run_id}")
            let retention = supported && feature?.durable == true &&
                (feature?.retention_seconds ?? 0) > 0 ? feature?.retention_seconds : nil
            let capabilities = RunRecoveryCapabilities(idempotencySupported: supported,
                durableStatusRetentionSeconds: retention,
                unknownResolutionSupported: document.features.run_unknown_resolution == true &&
                    route("run_unknown_resolution", "POST", "/v1/runs/{run_id}/resolve-unknown"))
            return capabilities
        } catch let error as APIError {
            let unsupported: Bool
            if let code = error.httpStatusHint {
                unsupported = code == 404 || code == 501
            } else {
                unsupported = false
            }
            if unsupported { return nil }
            throw error
        }
    }

    func unknownRunResolutionOffer(sessionID: String, runID: String) async throws -> UnknownRunResolutionOffer? {
        guard runStore.ownsUnknownResolutionCandidate(sessionID: sessionID, runID: runID) else {
            return nil
        }
        do {
            guard try await runRecoveryCapabilities()?.unknownResolutionSupported == true,
                  runStore.ownsUnknownResolutionCandidate(sessionID: sessionID, runID: runID) else {
                return nil
            }
            try Task.checkCancellation()
            let statusData = try await perform(requests.runStatus(runID: runID))
            try Task.checkCancellation()
            guard let document = RunStatusDocument(data: statusData, runID: runID, sessionID: sessionID),
                  document.status == "unknown", let admission = document.admissionID,
                  !admission.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let generation = document.executionGeneration, generation >= 0,
                  runStore.ownsUnknownResolutionCandidate(sessionID: sessionID, runID: runID) else {
                return nil
            }
            return UnknownRunResolutionOffer(sessionID: sessionID, runID: runID,
                admissionID: admission, executionGeneration: generation)
        } catch let error as APIError {
            if error.httpStatusHint == 404 { return nil }
            throw error
        }
    }

    func resolveUnknownRun(_ offer: UnknownRunResolutionOffer) async throws -> ActiveRunProbe {
        guard try await unknownRunResolutionOffer(
            sessionID: offer.sessionID, runID: offer.runID) == offer,
              runStore.ownsUnknownResolutionCandidate(
                sessionID: offer.sessionID, runID: offer.runID) else { return .unknown }
        try Task.checkCancellation()
        _ = try await perform(requests.resolveUnknownRun(runID: offer.runID,
            admissionID: offer.admissionID, executionGeneration: offer.executionGeneration))
        try Task.checkCancellation()
        let data = try await perform(requests.runStatus(runID: offer.runID))
        guard let document = RunStatusDocument(
            data: data, runID: offer.runID, sessionID: offer.sessionID),
              document.admissionID == offer.admissionID,
              let outcome = document.terminalOutcome,
              runStore.ownsUnknownResolutionCandidate(
                sessionID: offer.sessionID, runID: offer.runID),
              runStore.recordTerminal(runID: offer.runID, sessionID: offer.sessionID,
                  outcome: outcome, output: document.terminalOutput) else { return .unknown }
        clearFailedRunProbes(runID: offer.runID)
        return .terminal(outcome)
    }

    func fetchSessionRunEvidence(sessionID: String) async throws -> SessionRunEvidence {
        if runStore.settledHistoryRunID(sessionID: sessionID) != nil {
            return Self.evidence(sessionID, .absent, status: "history-settled")
        }
        guard let runID = runStore.runID(for: sessionID) else {
            guard let unresolvedID = runStore.unresolvedRunID(for: sessionID) else {
                return Self.evidence(sessionID, .absent)
            }
            if let terminal = runStore.terminalOutcome(sessionID: sessionID, runID: unresolvedID),
               runStore.recordTerminal(runID: unresolvedID, sessionID: sessionID, outcome: terminal) {
                return Self.evidence(sessionID, .absent)
            }
            if let retryAt = nextRunProbeAt[unresolvedID], Date().timeIntervalSince1970 < retryAt {
                return Self.evidence(sessionID, .unknown, runID: unresolvedID)
            }
            let proof = try await verifyUnresolvedRun(sessionID: sessionID, runID: unresolvedID)
            if case .terminal = proof, runStore.runID(for: sessionID) == nil,
               runStore.unresolvedRunID(for: sessionID) == nil {
                clearFailedRunProbes(runID: unresolvedID)
                return Self.evidence(sessionID, .absent)
            }
            if proof == .alive {
                return Self.evidence(sessionID, .active(unresolvedID), status: "running")
            }
            nextRunProbeAt[unresolvedID] = Date().timeIntervalSince1970 + 20
            return Self.evidence(sessionID, .unknown,
                runID: runStore.unresolvedRunID(for: sessionID))
        }
        if let retryAt = nextRunProbeAt[runID], Date().timeIntervalSince1970 < retryAt {
            return Self.evidence(sessionID, .unknown, runID: runID)
        }
        let document: RunStatusDocument
        switch try await lookupRunStatus(sessionID: sessionID, runID: runID) {
        case .notFound:
            _ = recordRunNotFound(runID: runID, sessionID: sessionID)
            return Self.evidence(sessionID, .unknown, runID: runID)
        case .unavailable:
            _ = recordProbeFailure(runID: runID)
            return Self.evidence(sessionID, .unknown, runID: runID)
        case .document(let value):
            document = value
        }
        guard runStore.runID(for: sessionID) == runID else {
            return Self.evidence(sessionID, .unknown, runID: runID)
        }
        return applyRunStatus(document, sessionID: sessionID, runID: runID,
            adoptingLiveRun: false, includeControls: true).1
    }

    private static func evidence(_ sessionID: String, _ kind: ActiveRunEvidence,
                                 runID: String? = nil,
                                 controls: GatewayPendingControlSnapshot? = nil,
                                 status: String? = nil) -> SessionRunEvidence {
        SessionRunEvidence(sessionID: sessionID, evidence: kind, pendingControls: controls,
            unavailableRunID: kind == .unknown ? runID : nil, serverStatus: status)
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
            nextRunProbeAt[runID] = Date().timeIntervalSince1970 + Double(min(60, 2 << exponent))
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
        let key = submissionKey ?? RunSubmissionIdentity.make()
        let response = try await successfulResponse(requests.startRun(
            sessionID: sessionID, text: inputText(text: text, attachments: attachments),
            model: nil, provider: nil, reasoningEffort: reasoningEffort,
            submissionKey: key))
        let receipt = try decodeAcceptedRun(response, sessionID: sessionID)
        indexAcceptedRun(receipt.runID, sessionID: sessionID,
                         submissionKey: key)
        return receipt.runID
    }

    func startAdmittedNativeTurn(sessionID: String, text: String,
        attachments: [ChatAttachmentPayload], reasoningEffort: String?,
        submissionKey: String?, replayingSince: Double? = nil,
        isCurrent: @MainActor () -> Bool) async throws -> AdmittedRunReceipt {
        guard let result = try await submitAdmittedRequest(sessionID: sessionID, text: text,
            attachments: attachments, reasoningEffort: reasoningEffort,
            submissionKey: submissionKey, requireFIFO: false,
            replayingSince: replayingSince, isCurrent: isCurrent) else {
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
        if let replayingSince {
            guard attachments.allSatisfy({
                !$0.path.contains(GatewayAttachmentPaths.webuiMarker)
            }) else { throw NativeChatServiceError.replayUnavailable }
            let capabilities = try await runRecoveryCapabilities()
            let age = Date().timeIntervalSince1970 - replayingSince
            guard let capabilities, capabilities.idempotencySupported,
                  let retention = capabilities.durableStatusRetentionSeconds,
                  age >= 0, age + 300 < Double(retention) else {
                throw NativeChatServiceError.replayUnavailable
            }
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
                  isCurrent(), !Task.isCancelled else { throw originalFailure }
            response = try await successfulResponse(request)
        }
        let receipt = try decodeAcceptedRun(response, sessionID: sessionID)
        if !requireFIFO {
            indexAcceptedRun(receipt.runID, sessionID: sessionID,
                             submissionKey: key)
        }
        return receipt
    }

    func adoptServerQueuedRunIdentity(sessionID: String, runID: String) -> Bool {
        guard !runID.isEmpty, !runStore.wasUserReleased(sessionID: sessionID, runID: runID),
              runStore.sessionID(owning: runID).map({ $0 == sessionID }) ?? true else {
            return false
        }
        if runStore.runID(for: sessionID) == runID ||
            runStore.terminalOutcome(sessionID: sessionID, runID: runID) != nil { return true }
        runStore.rememberQueued(runID: runID, sessionID: sessionID)
        return !runRecoveryUnavailable && runStore.runID(for: sessionID) == runID
    }

    func definitivelyRefusedSubmission(after error: Error) -> Bool {
        guard let error = error as? APIError, let status = error.httpStatusHint else { return false }
        if let code = error.serverCode {
            return [
                "permission_denied", "idempotency_key_conflict",
                "admission_conflict", "stale_generation", "invalid_params",
                "not_found",
            ].contains(code)
        }
        return [400, 401, 403, 404, 413, 422].contains(status)
    }

    func isSubmissionConflict(_ error: Error) -> Bool {
        guard let error = error as? APIError else { return false }
        return error.httpStatusHint == 409
            || error.serverCode == "idempotency_key_conflict"
            || error.serverCode == "admission_conflict"
    }

    func requiresWritableSessionFork(after error: Error) -> Bool {
        guard let error = error as? APIError else { return false }
        return error.httpStatusHint == 403
            && error.serverCode == "permission_denied"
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
                  Self.isBoolean(replayed) else { throw APIError.badResponse }
        default:
            throw APIError.badResponse
        }
        return AdmittedRunReceipt(runID: runID, sessionVerified: false)
    }

    private static func canReplayIdempotentSubmission(after error: Error) -> Bool {
        if error is CancellationError { return false }
        if let urlError = error as? URLError {
            return [.timedOut, .networkConnectionLost, .notConnectedToInternet,
                    .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                    .secureConnectionFailed, .cannotLoadFromNetwork].contains(urlError.code)
        }
        guard let apiError = error as? APIError else { return false }
        switch apiError {
        case .badResponse: return true
        case .http(let status, _), .serverHTTP(let status, _, _):
            return status == 408 || status == 425 || status == 429 ||
            (500...599).contains(status)
        }
    }

    private static func isBoolean(_ number: NSNumber) -> Bool {
#if canImport(CoreFoundation)
        CFGetTypeID(number) == CFBooleanGetTypeID()
#else
        number === NSNumber(value: true) || number === NSNumber(value: false)
#endif
    }

    private func indexAcceptedRun(_ runID: String, sessionID: String,
                                  submissionKey: String? = nil) {
        runStore.restoreAcceptedRunIdentity(
            sessionID: sessionID,
            runID: runID,
            submissionKey: submissionKey
        )
        clearFailedRunProbes(runID: runID)
    }

    private func inputText(text: String, attachments: [ChatAttachmentPayload]) -> String {
        guard !attachments.isEmpty else { return text }
        let lines = attachments.map {
            let path = GatewayAttachmentPaths.rewrite($0.path, gatewayDataPath: gatewayDataPath)
            return "[file: \($0.name) (\(path))]"
        }.joined(separator: "\n")
        let head = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return head.isEmpty ? lines : "\(head)\n\n\(lines)"
    }

    func stopNativeTurn(streamID: String) async throws {
        defer { clearFailedRunProbes(runID: streamID) }
        do {
            _ = try await perform(requests.stopRun(runID: streamID))
        } catch let error as APIError {
            if let code = error.httpStatusHint, code == 404 || code == 409 {
                throw ChatStopHTTPError.rejected(code)
            }
            throw error
        }
    }

    func steerNativeTurn(sessionID: String, text: String) async throws -> String? {
        guard let runID = runStore.runID(for: sessionID), !runID.isEmpty else { return "not_running" }
        do {
            _ = try await perform(requests.steerRun(runID: runID, text: text))
            return nil
        } catch let error as APIError {
            if error.httpStatusHint == 409 { return "not_running" }
            throw error
        }
    }

    func steerAdmittedNativeTurn(sessionID: String, runID: String,
                                 text: String) async throws -> AdmittedSteerResult {
        guard runStore.runID(for: sessionID) == runID else { return .refused }
        let (data, response) = try await transport.data(
            for: requests.steerRun(runID: runID, text: text))
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if response.statusCode == 409,
           let detail = root?["error"] as? [String: Any],
           let code = detail["code"] as? String,
           ["run_not_accepting_steer", "steer_not_accepted"].contains(code) { return .refused }
        guard (200...299).contains(response.statusCode) else {
            throw APIError.http(response.statusCode, "补充指令提交失败")
        }
        guard root?["run_id"] as? String == runID,
              root?["accepted"] as? Bool == true else { throw APIError.badResponse }
        return .accepted
    }

    func approveNativeTurn(runID: String, choice: String, requestID: String,
                           executionGeneration: Int) async throws -> String? {
        try await submitRunControl(requests.approveRun(runID: runID, choice: choice,
            requestID: requestID, executionGeneration: executionGeneration))
    }

    func clarifyNativeTurn(runID: String, answer: String, requestID: String,
                           executionGeneration: Int) async throws -> String? {
        try await submitRunControl(requests.clarifyRun(runID: runID, answer: answer,
            requestID: requestID, executionGeneration: executionGeneration))
    }

    private func submitRunControl(_ request: URLRequest) async throws -> String? {
        do {
            _ = try await perform(request)
            return nil
        } catch let error as APIError {
            if let code = error.httpStatusHint {
                if code == 409 { return "not_pending" }
                if code == 400 { return "rejected" }
            }
            throw error
        }
    }

    func streamNativeTurn(streamID: String, lastEventID: String?,
                          onFrame: (SSEFrame) async throws -> Bool) async throws {
        let terminalNames: Set<String> = ["run.completed", "run.cancelled",
            "run.interrupted", "run.failed"]
        let ownerSessionID = runStore.sessionID(owning: streamID)
        try await transport.events(for: requests.runEvents(
            runID: streamID, lastEventID: lastEventID)) { frame in
            let decoded = GatewayEventMap.transportFrame(frame)
            if let runID = decoded.runID, runID != streamID { return false }
            if let sessionID = decoded.sessionID {
                guard let ownerSessionID, sessionID == ownerSessionID else { return false }
            }
            for item in decoded.mapped {
                if terminalNames.contains(decoded.rawName),
                   let outcome = RunTerminalEvidence.outcome(of: item),
                   let sessionID = self.runStore.sessionID(owning: streamID),
                   sessionID == ownerSessionID,
                   self.runStore.recordTerminal(runID: streamID, sessionID: sessionID,
                       outcome: outcome, output: decoded.terminalOutput) {
                    self.clearFailedRunProbes(runID: streamID)
                }
                if try await onFrame(item) { return true }
            }
            if decoded.mapped.isEmpty,
               terminalNames.contains(decoded.rawName) || decoded.rawName == "error" {
                let synthetic = SSEFrame(event: "apperror",
                    data: #"{"message":"Invalid terminal event; status requires verification"}"#,
                    id: nil)
                if try await onFrame(synthetic) { return true }
            }
            return false
        }
    }

    func availableModels() async throws -> ModelCatalog {
        let data = try await perform(requests.modelOptions())
        guard GatewayModelCatalog.hasUsableModels(data) else {
            throw APIError.http(501, "网关未提供可用的模型目录。")
        }
        return try GatewayModelCatalog.options(data)
    }

    func searchSessions(query: String) async throws -> SessionSearchResponse {
        let rows = GatewaySessionFilter.search(try await sessions(), query: query)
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
