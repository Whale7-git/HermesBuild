import Foundation
import CoreFoundation
#if canImport(Combine)
import Combine
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 直连 Hermes 网关的后端。
///
/// 分工：
/// - 会话生命周期（列表 / fork / 改名 / 置顶 / 归档 / 删除 / 换模型）→ 网关。
///   网关自己的 `/fork` 会把消息真正复制进 `state.db`，所以分支会话有完整历史；
///   WebUI 的 `/api/session/branch` 只复制进它自己的 sidecar，网关侧是空会话。
/// - 聊天轮次 → 网关 `/v1/runs` + `/v1/runs/{id}/events`（两段式，与
///   `NativeChatService` 的「先拿 id 再订阅」天然对齐，且支持 `Last-Event-ID` 续传）。
/// - 附件使用网关 Files API；模型目录使用网关的模型选项。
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

    /// 网关容器里对应 WebUI `~/.hermes` 的路径，用于把上传返回的绝对路径
    /// 换成 agent 容器里真实存在的位置。空串表示不做映射。
    private let gatewayDataPath: String

    /// Unverifiable run statuses never mean "finished". A bounded budget
    /// converts repeated 404/unknown/5xx/malformed/network failures to a
    /// user-visible verification error while retaining the durable run ID.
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
            // 网关错误是 OpenAI 风格：{"error":{"message","type","code"}}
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

    /// 网关只用 API key，没有登录态概念。这里做一次轻量连通性检查：
    /// 401/403 视为「密钥不可用」，其余错误（网络不通等）照常抛出。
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
    /// 网关只认 `Authorization: Bearer`（`api_server._check_auth` 完全不看 cookie）。
    var attachmentAuthorization: AttachmentAuthorization { .bearer(apiKey) }
    var attachmentPreviewAuthorization: AttachmentAuthorization { attachmentAuthorization }

    /// 附件上传走网关自带的 `/v1/files`。
    ///
    /// 以前这里要求配一个 WebUI 地址去借它的 `/api/upload`，于是纯网关实例根本传不了附件。
    /// Gateway Files API 不存在时明确报错，不向 WebUI 重发带密钥的请求。
    func uploadAttachment(_ request: URLRequest,
                          onProgress: (@Sendable (AttachmentTransferProgress) -> Void)? = nil) async throws -> Data {
        // The multipart builder may already include Bearer; validate again before transport.
        // Bind upload authentication and endpoint to this exact Gateway origin.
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

    /// Authenticated Gateway Files upload for an already-admitted Outbox row.
    func uploadOutboxAttachment(sessionID: String, name: String, mime: String, bytes: Data) async throws -> ChatAttachmentPayload {
        let multipart = try await Task.detached(priority: .userInitiated) {
            try AttachmentMultipart(sessionID: sessionID, filename: name, mime: mime, data: bytes)
        }.value
        try Task.checkCancellation()
        let request = try multipart.request(baseURL: gatewayBaseURL, authorization: attachmentAuthorization)
        return try ChatAttachmentPayload(uploaded: UploadedAttachment(data: await uploadAttachment(request, onProgress: nil)))
    }

    /// 网关是只读转发层：没有归档列表、不能从指定消息处分支、不搜索正文、
    /// 用 API 密钥而不是密码。整会话复制仍然支持。
    var capabilities: BackendCapabilities { .gateway }

    /// 本轮 run 恢复记录写盘失败（F-55d）。
    ///
    /// `runStore` 是 `private`，UI 层看不到它内部的 `persistenceFailed`，这个标记
    /// 就会变成「只写不读」的死状态。这里做一次只读转发：写失败意味着「不自动重发」
    /// 的保证不再可靠，UI 需要据此提示「本轮恢复能力不可用」。
    ///
    /// 内存里的 run 记录仍然是对的（`GatewayRunStore.current()` 在写失败期间切到内存
    /// 真源，`runID(for:)` 照常返回正确值），所以这只影响「重启后能不能恢复」这一件事，
    /// 不应该阻断当前轮的发送或历史读取。
    ///
    /// **这是会翻转的瞬时值，不是粘滞标记**：每次写入都按本次 `persist` 结果重置，
    /// 失败后下一次成功写入会把它变回 false。所以 UI 若想「出现过就常驻提示」，
    /// 必须自己做 sticky（例如 `if backend.runRecoveryUnavailable { shown = true }`），
    /// 不能把这个属性直接绑到常驻横幅上——否则横幅会闪一下就消失。
    ///
    /// 两个类型都是 `@MainActor`，同 actor 内直接读，不需要额外隔离。
    var runRecoveryUnavailable: Bool { runStore.persistenceFailed }

    // MARK: - 会话

    func sessions() async throws -> [SessionSummary] {
        let decoded = try await GatewaySessionReader.all(requests: requests, load: perform)
        // P1：网关的列表接口不返回流式标记（`GatewayDecode` 里 `isStreaming: nil`），
        // 于是 `AppState.markCompletions` 依赖的「上一轮 true → 这一轮非 true」
        // 判定永远不成立，后台完成圆点与通知在纯网关模式下从不触发。
        //
        // 本地 `GatewayRunStore` 正好记着「哪个会话有未结束的 run」，而它只在
        // run 收到终态（completed/failed/cancelled/interrupted）或 404/unknown
        // 收敛时才 `finish`。用它补齐这个字段，不必新增网络往返。
        // Refresh known runs when returning to the list as well as inside a chat.
        // Unknown/network failure keeps the durable record; it is not completion.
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

    /// List availability never waits for status endpoints.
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
        // The deployed list route excludes archived rows and ignores include_archived.
        // Refuse hiding a session that this API cannot subsequently list/restore.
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

    /// 网关 fork：`create_session` + `get_messages(source)` + `replace_messages(fork, …)`，
    /// 消息真的复制进 state.db，所以新会话 `history` 不为 0。
    /// The deployed fork is a full copy; reject cutoff requests before any mutation.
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

    /// Read canonical message data without probing, restoring, retiring or
    /// otherwise modifying any Run. Unknown is deliberately not absence.
    func readHistoryPage(sessionID: String, before: Int?) async throws -> ChatSnapshot {
        let window = try await historyReader.read(sessionID: sessionID, before: before,
                                                   requests: requests, load: perform)
        return try GatewayDecode.snapshot(window.data, offset: window.offset,
                                          activeRunID: nil, requestedSessionID: sessionID,
                                          runStatusUnknown: true)
    }

    var separatesRunAndHistory: Bool { true }

    /// `run_unknown_resolution` is emitted only when the Gateway runs under
    /// session authority, whose durable turn lease serializes writers for the
    /// same conversation. The POST additionally uses an idempotency key.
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

    // Compatibility projection for existing list/recovery consumers.
    // Message reads have no execution authority of their own.
    func history(sessionID: String, before: Int?) async throws -> ChatSnapshot {
        let run = try await fetchSessionRunEvidence(sessionID: sessionID)
        let page = try await readHistoryPage(sessionID: sessionID, before: before)
        return try ChatSnapshot(page: page, run: run)
    }

    private static let liveRunStatuses: Set<String> = [
        "queued", "started", "running", "waiting_for_approval",
        "waiting_for_clarification", "stopping"
    ]

    /// An unresolved tombstone is sticky until the exact same Run reports a
    /// real terminal status. Alive and transient failure never resurrect it.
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
                // This probe is only entered for an existing tombstone. A
                // late alive response can prove that the endpoint still knows
                // the Run, but it cannot recreate local execution ownership.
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

    /// Confirm the existing tombstone against a real 404 from this Run.
    /// The normal poll may return a cached unknown or a transport failure.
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

    /// Persist exact history proof before the model retires its receipt. The
    /// backend clears only this Run's local index/tombstone and never creates
    /// terminal authority or retries the original POST.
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
            // Bypass cooldown. Never release a live or canonical unknown
            // Run on user confirmation alone. Exact terminal evidence can
            // also finish a previously interrupted local release.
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

    /// Terminal content evidence that does not require history to have caught up.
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
            // The history and receipt paths share this cooldown. Missing
            // status is never absence, and a second caller need not repeat GET.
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
        // A tombstone or explicit user release is terminal for this exact
        // local authority. Recheck both after the GET: a response that was
        // alive when issued must not recreate a Run retired while it was in
        // flight.
        guard !runStore.wasUserReleased(sessionID: sessionID, runID: runID),
              !runStore.wasHistorySettled(sessionID: sessionID, runID: runID) else {
            return .unknown
        }
        if runStore.unresolvedRunID(for: sessionID) == runID {
            // An exact status endpoint may still describe a Run after the
            // client's local index was retired. That proves the Run identity,
            // not permission to recreate local execution ownership.
            return .unresolved
        }
        // A terminal may have arrived on SSE while this GET was in flight.
        if let settled = runStore.terminalOutcome(sessionID: sessionID, runID: runID) {
            return .terminal(settled)
        }
        switch status {
        case "unknown" where Self.canonicalUnknown(root):
            // A canonical lost execution is a real state, not a transport
            // failure or a terminal result. Keep its exact identity available.
            clearFailedRunProbes(runID: runID)
            return .unknown
        case _ where Self.liveRunStatuses.contains(status):
            clearFailedRunProbes(runID: runID)
            // Only an existing exact local owner may remain alive. A receipt
            // without a local index is not proof that this GET was allowed to
            // recreate one; status callbacks can arrive after retirement.
            if runStore.runID(for: sessionID) != runID {
                return .unknown
            }
            return .alive
        case "completed", "failed", "cancelled", "interrupted":
            clearFailedRunProbes(runID: runID)
            // The Run's own final reply. Persisted with the terminal outcome so
            // a conversation can be settled even while history lags behind.
            let output = Self.terminalOutput(from: root)
            guard let terminal = RunTerminalStatus(rawValue: status),
                  runStore.recordTerminal(runID: runID, sessionID: sessionID,
                                          outcome: terminal, output: output) else { return .unknown }
            return .terminal(terminal)
        default:
            return recordProbeFailure(runID: runID)
        }
    }

    /// Decode independent capabilities conservatively. A malformed optional
    /// feature cannot disable another correctly advertised contract.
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

    // Upstream canonical admission contract (api_server_authority_runs.py):
    // only an owned status=unknown with exact admission/generation is eligible.
    // Capabilities are fetched from the current deployment, never inferred
    // from a backend kind, a missing Run, or a previous successful request.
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
        // The user confirmed the displayed epoch. Re-read both capability and
        // status immediately before mutation; a different generation must not
        // be accepted by silently substituting a fresh offer.
        guard try await unknownRunResolutionOffer(sessionID: offer.sessionID, runID: offer.runID) == offer,
              runStore.ownsUnknownResolutionCandidate(sessionID: offer.sessionID, runID: offer.runID) else { return .unknown }
        try Task.checkCancellation()
        _ = try await perform(requests.resolveUnknownRun(runID: offer.runID,
            admissionID: offer.admissionID, executionGeneration: offer.executionGeneration))
        // An acknowledgement is not terminal proof. A fresh, exact GET is
        // required and no failure path repeats the resolution or chat POST.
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

    /// Scoped execution-index lookup. No messages GET is performed here.
    /// An absent local index is not completion evidence for an accepted Run.
    func fetchSessionRunEvidence(sessionID: String) async throws -> SessionRunEvidence {
        if runStore.settledHistoryRunID(sessionID: sessionID) != nil {
            return SessionRunEvidence(sessionID: sessionID, evidence: .absent, pendingControls: nil,
                serverStatus: "history-settled")
        }
        guard let runID = runStore.runID(for: sessionID) else {
            guard let unresolvedID = runStore.unresolvedRunID(for: sessionID) else {
                return SessionRunEvidence(sessionID: sessionID, evidence: .absent, pendingControls: nil)
            }
            // A tombstone may outlive the model receipt (including a crash).
            // Give the exact original Run a read-only path to converge; never
            // infer absence from a 404, an old reply, or elapsed time.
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

    /// Only real 404 responses contribute to the bounded not-found window.
    /// A transport error/5xx has no authority to retire a Run.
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

    /// Files API returns server references; the existing input adapter passes
    /// these references to the agent without a second upload.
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
        // Send exactly once. An old server may ignore this optional header.
        // Never retry a failed keyed request or fall back to an unkeyed POST.
        let response = try await successfulResponse(try requests.startRun(
            sessionID: sessionID, text: body, model: nil, provider: nil,
            reasoningEffort: reasoningEffort, submissionKey: submissionKey ?? RunSubmissionIdentity.make()))
        let receipt = try decodeAcceptedRun(response, sessionID: sessionID)
        indexAcceptedRun(receipt.runID, sessionID: sessionID)
        return receipt.runID
    }

    /// Only the new Outbox path can opt into this operation. Build one
    /// immutable request, using this backend's fixed origin and credential.
    /// An in-flight retry reuses the same URLRequest. Recovery of a prior
    /// durable request has a separate attempt budget and never retries here.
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
            // Old records store their upload references before optional
            // instance path mapping. The mapping can change across launches.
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
            // A first keyed POST does not need a capability round trip. The
            // idempotency header is harmless when ignored, and retry authority
            // is still checked from scratch only after a transport failure.
            before = nil
        }
        if requireFIFO {
            // Canonical session authority is advertised through unknown-run
            // resolution and uses a durable per-session turn lease. Without
            // that authenticated contract, keep the follower in the local
            // Outbox and do not POST.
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
                  Self.isReplayableTransportFailure(error),
                  before == nil || (
                    before?.idempotencySupported == true &&
                    before?.durableStatusRetentionSeconds != nil) else {
                throw error
            }
            let after = try? await runRecoveryCapabilities()
            guard isCurrent(), !Task.isCancelled,
                  let after, after.idempotencySupported,
                  let newRetention = after.durableStatusRetentionSeconds else { throw originalFailure }
            // Conservatively reserve an entire network resource timeout plus
            // a margin. Monotonic time prevents a wall-clock jump from
            // making an expired reservation appear retryable.
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            let provenRetention = min(
                newRetention,
                before?.durableStatusRetentionSeconds ?? newRetention)
            guard elapsed >= 0, elapsed + 60 < Double(provenRetention) else {
                throw originalFailure
            }
            // Exactly one recovery attempt, no recursion and no unkeyed fallback.
            response = try await successfulResponse(request)
        }
        let receipt = try decodeAcceptedRun(response, sessionID: sessionID)
        if !requireFIFO, isCurrent() {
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

    private static func isReplayableTransportFailure(_ error: Error) -> Bool {
        if let url = error as? URLError {
            switch url.code {
            case .timedOut, .networkConnectionLost, .notConnectedToInternet,
                 .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed: return true
            default: return false
            }
        }
        if case APIError.http(let code, _) = error { return [500, 502, 503, 504].contains(code) }
        return false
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
            // The Codex compatibility gateway includes a Boolean replay marker.
            guard let replayed = root["replayed"] as? NSNumber,
                  CFGetTypeID(replayed) == CFBooleanGetTypeID() else { throw APIError.badResponse }
        default:
            throw APIError.badResponse
        }
        // Both envelopes acknowledge the POST. Only an exact Run status
        // observation can bind the accepted Run to this Session.
        return AdmittedRunReceipt(runID: runID, sessionVerified: false)
    }

    private func indexAcceptedRun(_ runID: String, sessionID: String) {
        runStore.remember(runID: runID, sessionID: sessionID)
        clearFailedRunProbes(runID: runID)
    }

    /// 新会话可能的附件形态：已上传的引用以绝对路径追加，让 agent 用 read_file 取。
    /// 网关的 `input` 只接受文本，所以这是唯一无损的方式。
    ///
    /// 格式与 QQ 适配器一致（`[file: 名字 (路径)]`）：那是 agent 已经认识、
    /// 且各平台入站消息里出现过同一种写法的形态，模型不需要额外解释就知道去读路径。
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
        // A fresh status GET must be allowed after every STOP attempt, including
        // 404/409 and transport failures. None of those responses proves a
        // terminal Run, so the durable Run identity must remain untouched.
        defer { clearFailedRunProbes(runID: streamID) }
        do {
            _ = try await perform(try requests.stopRun(runID: streamID))
        } catch let error as APIError {
            if case .http(let code, _) = error, code == 404 || code == 409 {
                throw ChatStopHTTPError.rejected(code)
            }
            throw error
        }
        // A 2xx is an acknowledgement, not a terminal state. Keep the record
        // until GET status and final history confirm the exact Run has ended.
    }

    /// 引导：网关原生 `/v1/runs/{id}/steer`，不需要 WebUI 转发。
    /// 返回 nil 表示已受理；非 nil 是给调用方的降级原因。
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

    /// Bind a steer receipt to the exact Run. Ownership errors can also
    /// return 409, so only explicit non-admission permits an ordinary turn.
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

    /// Canonical approval answers must carry prompt identity and generation.
    func approveNativeTurn(runID: String, choice: String, requestID: String,
                           executionGeneration: Int) async throws -> String? {
        do {
            _ = try await perform(try requests.approveRun(
                runID: runID, choice: choice, requestID: requestID,
                executionGeneration: executionGeneration))
            return nil
        } catch let error as APIError {
            // 409 = 这个审批已经不在等待了（超时、被别处处理、或 run 已结束）。
            // 告诉调用方原因，让它把卡片收掉并提示刷新，而不是反复重试。
            if case .http(let code, _) = error {
                if code == 409 { return "not_pending" }
                if code == 400 { return "rejected" }
            }
            throw error
        }
    }

    /// 网关原生补充信息回传。`answer` 是原始文本或所选选项文字，服务端负责解析
    /// （认编号、认标签、认多选），客户端不做映射。
    func clarifyNativeTurn(runID: String, answer: String, requestID: String,
                           executionGeneration: Int) async throws -> String? {
        do {
            _ = try await perform(try requests.clarifyRun(
                runID: runID, answer: answer, requestID: requestID,
                executionGeneration: executionGeneration))
            return nil
        } catch let error as APIError {
            // 409 not_pending：这条 clarify 已超时或被别处处理。
            // 400：字段合同不匹配（generation 过期、answer 缺失），
            // 与审批不同——clarify 的 400 多半是 generation 变了，重试也没用。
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
        // 终态判定必须在 map 循环**之外**独立执行：map 对无法解析的帧返回空数组，
        // 若把 finish 嵌在循环里，坏帧会让 run 永远悬挂（下次启动锁发送）。
        let terminalRawNames: Set<String> = [
            "run.completed", "run.cancelled", "run.interrupted", "run.failed"
        ]
        let ownerSessionID = runStore.sessionID(owning: streamID)
        try await transport.events(for: request) { frame in
            let decoded = GatewayEventMap.transportFrame(frame)
            // The authenticated stream URL binds legacy frames that omit IDs.
            // Any explicit identity must agree before the frame reaches the
            // transcript or terminal evidence store.
            if let runID = decoded.runID, runID != streamID { return false }
            if let sessionID = decoded.sessionID {
                guard let ownerSessionID, sessionID == ownerSessionID else { return false }
            }
            let rawName = decoded.rawName
            let mapped = decoded.mapped
            // Commit exact status and output before handing the terminal to
            // the model. Its protected archive can then retire that body.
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

    // A-17：原来这里有一个 `sessionsForFiltering()` 只是 `try await sessions()` 的
    // 纯转发，唯一的调用点就是下面的 `searchSessions`。它不是协议要求
    // （`SessionDiscoveryService` 只声明 `searchSessions` / `archivedSessions`），
    // 已删除，调用点直接走 `sessions()`。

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
