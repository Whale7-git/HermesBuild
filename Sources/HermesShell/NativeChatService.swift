import Foundation

enum AdmittedSteerResult: Equatable, Sendable {
    case accepted
    case refused
}

struct AdmittedRunReceipt: Equatable, Sendable {
    let runID: String
    var sessionVerified = true
}

enum ActiveRunProbe: Equatable, Sendable {
    case alive
    case terminal(RunTerminalStatus)
    case unresolved
    case unknown
}

struct UnknownRunResolutionOffer: Equatable, Sendable {
    let sessionID: String
    let runID: String
    let admissionID: String
    let executionGeneration: Int
}

enum RunSubmissionIdentity {
    static func make() -> String { "hermes-ios-" + UUID().uuidString.lowercased() }
    static func valid(_ key: String) -> Bool {
        !key.isEmpty && key.utf8.count <= 255 && key.utf8.allSatisfy { (33...126).contains($0) }
    }
}

struct RunRecoveryCapabilities: Equatable, Sendable {
    let idempotencySupported: Bool
    let durableStatusRetentionSeconds: Int?
    let unknownResolutionSupported: Bool
}

@MainActor
protocol NativeChatService:AnyObject {
    func uploadOutboxAttachment(sessionID: String, name: String, mime: String, bytes: Data) async throws -> ChatAttachmentPayload
    func requiresAuthentication(after error: Error) -> Bool
    var runRecoveryUnavailable: Bool { get }
    var supportsReasoningEffort: Bool { get }
    var carriesRunSubmissionIdentity: Bool { get }
    func runRecoveryCapabilities() async throws -> RunRecoveryCapabilities?
    var separatesRunAndHistory: Bool { get }
    func verifiesServerFIFOAdmission() async -> Bool
    func fetchSessionRunEvidence(sessionID: String) async throws -> SessionRunEvidence
    func history(sessionID:String,before:Int?) async throws -> ChatSnapshot
    func readHistoryPage(sessionID: String, before: Int?) async throws -> ChatSnapshot
    func probeActiveRun(sessionID:String,runID:String) async throws -> ActiveRunProbe
    func runTerminalOutput(sessionID: String, runID: String) -> String?
    func retireTerminalOutput(sessionID: String, runID: String)
    func settledTerminalRunID(sessionID: String) -> String?
    func verifiedTerminalOutcome(sessionID: String, runID: String) -> RunTerminalStatus?
    func restoreVerifiedRunTerminal(sessionID: String, runID: String, outcome: RunTerminalStatus)
    func restoreAcceptedRunIdentity(sessionID: String, runID: String)
    func wasMissingRunReleased(sessionID: String, runID: String) -> Bool
    func wasHistorySettled(sessionID: String, runID: String) -> Bool
    func canSettleHistoryContent(sessionID: String, runID: String) -> Bool
    func confirmsMissingRunForHistorySettlement(sessionID: String, runID: String) async throws -> Bool
    func restoreHistorySettlement(_ proof: HistoryContentSettlement,
                                  sessionID: String, runID: String) -> Bool
    func settleHistoryContent(sessionID: String, runID: String,
                              proof: HistoryContentSettlement) -> Bool
    func releaseMissingRunAfterUserConfirmation(sessionID: String, runID: String) async throws -> Bool
    func unknownRunResolutionOffer(sessionID: String, runID: String) async throws -> UnknownRunResolutionOffer?
    func resolveUnknownRun(_ offer: UnknownRunResolutionOffer) async throws -> ActiveRunProbe
    func startNativeTurn(sessionID:String,text:String) async throws -> String
    func startNativeTurn(sessionID:String,text:String,attachments:[ChatAttachmentPayload]) async throws -> String
    func startNativeTurn(sessionID:String,text:String,attachments:[ChatAttachmentPayload],
                         reasoningEffort:String?) async throws -> String
    func startNativeTurn(sessionID:String,text:String,attachments:[ChatAttachmentPayload],
                         reasoningEffort:String?, submissionKey:String?) async throws -> String
    func startAdmittedNativeTurn(sessionID: String, text: String,
        attachments: [ChatAttachmentPayload], reasoningEffort: String?,
        submissionKey: String?, replayingSince: Double?,
        isCurrent: @MainActor () -> Bool) async throws -> AdmittedRunReceipt
    func writableSessionFork(for sessionID: String) async throws -> String?
    func isSubmissionConflict(_ error: Error) -> Bool
    func requiresWritableSessionFork(after error: Error) -> Bool
    func definitivelyRefusedSubmission(after error: Error) -> Bool
    func enqueueAdmittedNativeTurn(sessionID: String, text: String,
        attachments: [ChatAttachmentPayload], reasoningEffort: String?,
        submissionKey: String, isCurrent: @MainActor () -> Bool) async throws -> String?
    func adoptServerQueuedRunIdentity(sessionID: String, runID: String) -> Bool
    func stopNativeTurn(streamID:String) async throws
    func steerNativeTurn(sessionID:String,text:String) async throws -> String?
    func steerAdmittedNativeTurn(sessionID: String, runID: String,
                                 text: String) async throws -> AdmittedSteerResult
    func streamNativeTurn(streamID:String,lastEventID:String?,onFrame:(SSEFrame) async throws -> Bool) async throws
    func approveNativeTurn(runID:String,choice:String,requestID:String,
                           executionGeneration:Int) async throws -> String?
    func clarifyNativeTurn(runID:String,answer:String,requestID:String,
                           executionGeneration:Int) async throws -> String?
}

extension NativeChatService {
    func uploadOutboxAttachment(sessionID: String, name: String, mime: String, bytes: Data) async throws -> ChatAttachmentPayload {
        throw NativeChatServiceError.attachmentsUnsupported
    }
    func enqueueAdmittedNativeTurn(sessionID: String, text: String,
        attachments: [ChatAttachmentPayload], reasoningEffort: String?,
        submissionKey: String, isCurrent: @MainActor () -> Bool) async throws -> String? { nil }
    func adoptServerQueuedRunIdentity(sessionID: String, runID: String) -> Bool { false }

    func startAdmittedNativeTurn(sessionID: String, text: String,
        attachments: [ChatAttachmentPayload], reasoningEffort: String?,
        submissionKey: String?, replayingSince: Double?,
        isCurrent: @MainActor () -> Bool) async throws -> AdmittedRunReceipt {
        guard replayingSince == nil else { throw NativeChatServiceError.replayUnavailable }
        guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
        let runID = try await startNativeTurn(sessionID: sessionID, text: text,
            attachments: attachments, reasoningEffort: reasoningEffort, submissionKey: submissionKey)
        return AdmittedRunReceipt(runID: runID)
    }
    func writableSessionFork(for sessionID: String) async throws -> String? { nil }
    func isSubmissionConflict(_ error: Error) -> Bool { false }
    func requiresWritableSessionFork(after error: Error) -> Bool { false }
    func definitivelyRefusedSubmission(after error: Error) -> Bool { false }
    func requiresAuthentication(after error: Error) -> Bool { false }
    var runRecoveryUnavailable: Bool { false }
    var supportsReasoningEffort: Bool { false }
    var carriesRunSubmissionIdentity: Bool { false }
    var separatesRunAndHistory: Bool { false }
    func verifiesServerFIFOAdmission() async -> Bool { false }
    func fetchSessionRunEvidence(sessionID: String) async throws -> SessionRunEvidence {
        SessionRunEvidence(sessionID: sessionID, evidence: .unknown, pendingControls: nil)
    }
    func runRecoveryCapabilities() async throws -> RunRecoveryCapabilities? { nil }
    func readHistoryPage(sessionID: String, before: Int?) async throws -> ChatSnapshot {
        try await history(sessionID: sessionID, before: before)
    }
    func probeActiveRun(sessionID:String,runID:String) async throws -> ActiveRunProbe { .unknown }
    func runTerminalOutput(sessionID: String, runID: String) -> String? { nil }
    func retireTerminalOutput(sessionID: String, runID: String) {}
    func settledTerminalRunID(sessionID: String) -> String? { nil }
    func verifiedTerminalOutcome(sessionID: String, runID: String) -> RunTerminalStatus? { nil }
    func restoreVerifiedRunTerminal(sessionID: String, runID: String, outcome: RunTerminalStatus) {}
    func restoreAcceptedRunIdentity(sessionID: String, runID: String) {}
    func wasMissingRunReleased(sessionID: String, runID: String) -> Bool { false }
    func wasHistorySettled(sessionID: String, runID: String) -> Bool { false }
    func canSettleHistoryContent(sessionID: String, runID: String) -> Bool { false }
    func confirmsMissingRunForHistorySettlement(sessionID: String, runID: String) async throws -> Bool { false }
    func restoreHistorySettlement(_ proof: HistoryContentSettlement,
                                  sessionID: String, runID: String) -> Bool { false }
    func settleHistoryContent(sessionID: String, runID: String,
                              proof: HistoryContentSettlement) -> Bool { false }
    func releaseMissingRunAfterUserConfirmation(sessionID: String, runID: String) async throws -> Bool { false }
    func unknownRunResolutionOffer(sessionID: String, runID: String) async throws -> UnknownRunResolutionOffer? { nil }
    func resolveUnknownRun(_ offer: UnknownRunResolutionOffer) async throws -> ActiveRunProbe { .unknown }
    func steerNativeTurn(sessionID:String,text:String) async throws -> String? { "unsupported" }
    func steerAdmittedNativeTurn(sessionID: String, runID: String,
                                 text: String) async throws -> AdmittedSteerResult { .refused }
    func approveNativeTurn(runID:String,choice:String,requestID:String,
                           executionGeneration:Int) async throws -> String? { "unsupported" }
    func clarifyNativeTurn(runID:String,answer:String,requestID:String,
                           executionGeneration:Int) async throws -> String? { "unsupported" }
    func startNativeTurn(sessionID:String,text:String,attachments:[ChatAttachmentPayload]) async throws -> String {
        guard attachments.isEmpty else { throw NativeChatServiceError.attachmentsUnsupported }
        return try await startNativeTurn(sessionID:sessionID,text:text)
    }
    func startNativeTurn(sessionID:String,text:String,attachments:[ChatAttachmentPayload],
                         reasoningEffort:String?) async throws -> String {
        guard reasoningEffort == nil else { throw NativeChatServiceError.reasoningUnsupported }
        return try await startNativeTurn(sessionID:sessionID,text:text,attachments:attachments)
    }
    func startNativeTurn(sessionID:String,text:String,attachments:[ChatAttachmentPayload],
                         reasoningEffort:String?, submissionKey:String?) async throws -> String {
        guard submissionKey == nil else { throw NativeChatServiceError.submissionIdentityUnsupported }
        return try await startNativeTurn(sessionID:sessionID,text:text,attachments:attachments,
                                         reasoningEffort:reasoningEffort)
    }
}

enum NativeChatServiceError: LocalizedError {
    case attachmentsUnsupported, reasoningUnsupported, submissionIdentityUnsupported, replayUnavailable
    var errorDescription: String? {
        switch self {
        case .attachmentsUnsupported: return "当前聊天服务未实现附件发送，附件未提交。"
        case .reasoningUnsupported: return "当前聊天后端不支持推理强度覆盖，消息未发送；请改用服务端默认。"
        case .submissionIdentityUnsupported: return "当前服务无法携带发送标识，本次未发送。"
        case .replayUnavailable: return "未能确认原消息仍可安全重试，已保留发送记录。"
        }
    }
}

extension ChatAttachmentPayload {
    init(historyPath: String) {
        let name = (historyPath as NSString).lastPathComponent
        let ext = (historyPath as NSString).pathExtension.lowercased()
        let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "tif", "bmp"]
        let isImage = imageExtensions.contains(ext)
        let mime: String
        if isImage {
            mime = ext == "jpg" ? "image/jpeg" : "image/\(ext)"
        } else {
            mime = "application/octet-stream"
        }
        self.init(name: name, path: historyPath, mime: mime, size: 0, isImage: isImage)
    }
}

@MainActor
final class RecoveryScheduler {
    static let shared = RecoveryScheduler()
    struct OwnerKey: Hashable {
        let scope: String
        let session: String
    }
    private var owners: [OwnerKey: (ticket: UUID, task: Task<Void, Never>)] = [:]

    func startOwner(key: OwnerKey, ticket: UUID,
                    onFinish: @escaping @MainActor () -> Void = {},
                    operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        owners[key]?.task.cancel()
        let task = Task { [weak self] in
            defer {
                if self?.owners[key]?.ticket == ticket { self?.owners.removeValue(forKey: key) }
                onFinish()
            }
            guard !Task.isCancelled else { return }
            await operation()
        }
        owners[key] = (ticket, task)
        return task
    }
    private struct Waiter {
        let id: UUID
        let instance: String
        let session: String
        let continuation: CheckedContinuation<Void, Error>
    }
    private let globalLimit: Int
    private let instanceLimit: Int
    private var waiting: [Waiter] = []
    private var running: [UUID: (instance: String, session: String)] = [:]

    init(globalLimit: Int = 4, instanceLimit: Int = 2) {
        self.globalLimit = max(1, globalLimit)
        self.instanceLimit = max(1, instanceLimit)
    }

    static func mayAdmit(instance: String, session: String,
                         active: [(instance: String, session: String)],
                         globalLimit: Int, instanceLimit: Int) -> Bool {
        active.count < globalLimit &&
            active.filter { $0.instance == instance }.count < instanceLimit &&
            !active.contains { $0.instance == instance && $0.session == session }
    }

    private func drain() {
        while let index = waiting.firstIndex(where: { waiter in
            Self.mayAdmit(instance: waiter.instance, session: waiter.session,
                active: Array(running.values), globalLimit: globalLimit, instanceLimit: instanceLimit)
        }) {
            let waiter = waiting.remove(at: index)
            running[waiter.id] = (waiter.instance, waiter.session)
            waiter.continuation.resume()
        }
    }

    private func cancelWaiting(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
        drain()
    }

    func perform<T>(instance: String, session: String,
                    operation: () async throws -> T) async throws -> T {
        let id = UUID()
        try Task.checkCancellation()
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                waiting.append(Waiter(id: id, instance: instance, session: session, continuation: continuation))
                drain()
            }
        }, onCancel: {
            Task { @MainActor [weak self] in self?.cancelWaiting(id) }
        })
        defer { running.removeValue(forKey: id); drain() }
        try Task.checkCancellation()
        return try await operation()
    }
}

enum GatewayRunObservation: Equatable, Sendable {
    case none
    case active(runID: String)
    case unknown(runID: String?)
    case settled(runID: String, outcome: RunTerminalStatus)

    var isActive: Bool {
        if case .active = self { return true }
        return false
    }
    var isUnknown: Bool {
        if case .unknown = self { return true }
        return false
    }

    mutating func observe(_ observation: Self) {
        if case .settled(let id, _) = self {
            switch observation {
            case .none, .unknown(runID: nil): return
            case .active(let incoming) where incoming == id: return
            case .unknown(let incoming) where incoming == id: return
            case .settled: return
            default: break
            }
        }
        self = observation
    }

    var label: String {
        switch self {
        case .none: return "none"
        case .active: return "active"
        case .unknown: return "unknown"
        case .settled(_, let outcome): return "settled(\(outcome))"
        }
    }
}

enum GatewayStreamActivity: Equatable, Sendable {
    case detached
    case streaming(connected: Bool)
    case reconnecting
    case stopping
}

struct ChatRunContext: Equatable, Sendable {
    let instanceScope: String
    let sessionID: String
    let runID: String
    let revision: UInt

    func matches(instanceScope: String, sessionID: String, runID: String?,
                 revision: UInt, suspended: Bool) -> Bool {
        !suspended && !self.runID.isEmpty
            && self.instanceScope == instanceScope && self.sessionID == sessionID
            && self.runID == runID && self.revision == revision
    }
}
