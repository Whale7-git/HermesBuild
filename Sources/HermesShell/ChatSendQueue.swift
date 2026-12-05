import Foundation

enum QueueEditorExitPolicy {
    static func needsDiscardConfirmation(editingID: String?, original: String, current: String) -> Bool {
        editingID != nil && original != current
    }
}

struct OutboxAttachmentReference: Equatable, Codable, Sendable {
    let id: UUID
    let name: String
}

enum ChatQueuedAdmission: Equatable {
    case admitted(at: Double, reasoningEffort: String?)
    case legacyRestored

    var isAdmitted: Bool {
        if case .admitted = self { return true }
        return false
    }
}

/// A durable Outbox message.
///
/// `lifecycle` is the sole runtime and persistence source of truth.
/// Submission key, submission time, Run ID and attempt count are read from it.
struct ChatQueuedTurn: Identifiable, Equatable {
    static let maximumCount = 20
    static let maximumKnownIDs = 256

    let id: String
    var text: String
    var attachments: [ChatAttachmentPayload]
    var composerText: String
    var origin: ChatSendOrigin
    var automaticAfterStreamID: String?
    var historyEnd: Int?
    var knownIDs: Set<String>
    var admittedAt: Double?
    var admittedReasoningEffort: String?
    var steerRunID: String?
    var stagedAttachments: [OutboxAttachmentReference]
    var terminalStatus: RunTerminalStatus?
    var terminalAllowsEmptyReply: Bool?
    var commandAllowsEmptyReply: Bool?

    private(set) var lifecycle: MessageLifecycleRecord

    var submittedAt: Double? {
        get { lifecycle.submittedAt }
        set { lifecycle.replaceSubmittedAt(newValue) }
    }

    var submissionKey: String? {
        get { lifecycle.submissionKey }
        set { lifecycle.replaceSubmissionKey(newValue) }
    }

    var acceptedRunID: String? {
        get { lifecycle.runID }
        set { lifecycle.replaceRunID(newValue) }
    }

    var keyedReplayAttempts: Int? {
        get { lifecycle.attemptCount == 0 ? nil : lifecycle.attemptCount }
        set { lifecycle.replaceAttemptCount(newValue ?? 0) }
    }

    init(
        id: String = UUID().uuidString,
        text: String,
        attachments: [ChatAttachmentPayload],
        composerText: String,
        origin: ChatSendOrigin,
        automaticAfterStreamID: String?,
        delivery: ChatQueuedDelivery = .waiting,
        historyEnd: Int? = nil,
        knownIDs: Set<String> = [],
        submittedAt: Double? = nil,
        submissionKey: String? = nil,
        admittedAt: Double? = nil,
        admittedReasoningEffort: String? = nil,
        steerRunID: String? = nil,
        acceptedRunID: String? = nil,
        keyedReplayAttempts: Int? = nil,
        stagedAttachments: [OutboxAttachmentReference] = []
    ) {
        self.id = id
        self.text = text
        self.attachments = attachments
        self.composerText = composerText
        self.origin = origin
        self.automaticAfterStreamID = automaticAfterStreamID
        self.historyEnd = historyEnd
        self.knownIDs = knownIDs
        self.admittedAt = admittedAt
        self.admittedReasoningEffort = admittedReasoningEffort
        self.steerRunID = steerRunID
        self.stagedAttachments = stagedAttachments
        self.terminalStatus = nil
        self.terminalAllowsEmptyReply = nil
        self.commandAllowsEmptyReply = nil
        self.lifecycle = MessageLifecycleRecord(
            phase: Self.phase(for: delivery),
            submissionKey: submissionKey,
            runID: acceptedRunID,
            submittedAt: submittedAt,
            attemptCount: keyedReplayAttempts ?? 0)
    }

    var state: MessageLifecyclePhase {
        get { lifecycle.phase }
        set {
            let preservesRun = newValue == .accepted || newValue == .delivered
                || newValue == .ambiguous
            let preservesSubmission = newValue != .queued
            lifecycle = MessageLifecycleRecord(
                phase: newValue,
                submissionKey: lifecycle.submissionKey,
                runID: preservesRun ? lifecycle.runID : nil,
                submittedAt: preservesSubmission ? lifecycle.submittedAt : nil,
                attemptCount: lifecycle.attemptCount)
        }
    }

    var delivery: ChatQueuedDelivery {
        get { userStatus.queuedDelivery }
        set { state = Self.phase(for: newValue) }
    }

    var userStatus: UserMessageStatus { UserMessageStatus(phase: lifecycle.phase) }
    var deliveryState: ChatDeliveryState { userStatus.deliveryState }

    var createdAt: Double { admittedAt ?? submittedAt ?? 0 }
    var idempotencyKey: String? { submissionKey }
    var runID: String? { acceptedRunID }
    var attempts: Int { keyedReplayAttempts ?? 0 }
    var attachmentNames: [String] { attachments.map(\.name) + stagedAttachments.map(\.name) }
    var isWaiting: Bool { lifecycle.phase == .queued }
    var needsReconcile: Bool { lifecycle.phase == .submitting }
    var admission: ChatQueuedAdmission {
        admittedAt.map { .admitted(at: $0, reasoningEffort: admittedReasoningEffort) } ?? .legacyRestored
    }
    var requiresAdmissionMigration: Bool { isWaiting && !admission.isAdmitted }

    var summary: String {
        let names = attachmentNames.joined(separator: "、")
        return names.isEmpty ? text : "\(text)\n附件：\(names)"
    }

    @discardableResult
    mutating func beginSubmission(submissionKey: String, at time: Double) -> Bool {
        guard lifecycle.apply(.begin(submissionKey: submissionKey, at: time)) else { return false }
        return true
    }

    @discardableResult
    mutating func resumeExactRequest(at time: Double) -> Bool {
        guard lifecycle.apply(.resumeExactRequest(at: time)) else { return false }
        return true
    }

    @discardableResult
    mutating func accept(runID: String) -> Bool {
        guard lifecycle.apply(.accepted(runID: runID)) else { return false }
        return true
    }

    @discardableResult
    mutating func recordAcceptedRun(_ runID: String) -> Bool {
        if lifecycle.phase == .accepted || lifecycle.phase == .delivered {
            guard !runID.isEmpty else { return false }
            lifecycle = MessageLifecycleRecord(
                phase: lifecycle.phase,
                submissionKey: lifecycle.submissionKey,
                runID: runID,
                submittedAt: lifecycle.submittedAt,
                attemptCount: lifecycle.attemptCount)
            return true
        }
        return accept(runID: runID)
    }

    @discardableResult
    mutating func markAmbiguous() -> Bool {
        guard lifecycle.apply(.ambiguous) else { return false }
        return true
    }

    @discardableResult
    mutating func recordAmbiguousRun(_ runID: String?) -> Bool {
        guard nextRunID(runID) else { return false }
        if lifecycle.phase == .accepted || lifecycle.phase == .delivered {
            lifecycle = MessageLifecycleRecord(
                phase: .ambiguous,
                submissionKey: lifecycle.submissionKey,
                runID: runID,
                submittedAt: lifecycle.submittedAt,
                attemptCount: lifecycle.attemptCount)
            return true
        }
        return markAmbiguous()
    }

    @discardableResult
    mutating func markRejected() -> Bool {
        guard lifecycle.apply(.rejected) else { return false }
        return true
    }

    @discardableResult
    mutating func retryAfterRejection(submissionKey: String, at time: Double) -> Bool {
        guard lifecycle.apply(.retry(submissionKey: submissionKey, at: time)) else { return false }
        return true
    }

    @discardableResult
    mutating func retryAfterProvenAbsence(submissionKey: String, at time: Double) -> Bool {
        guard lifecycle.apply(.retryAfterProvenAbsence(submissionKey: submissionKey, at: time)) else {
            return false
        }
        return true
    }

    @discardableResult
    mutating func markDelivered() -> Bool {
        guard lifecycle.apply(.delivered) else { return false }
        return true
    }

    private func nextRunID(_ runID: String?) -> Bool {
        runID?.isEmpty != true
    }

    var hasRecoveryEvidence: Bool {
        guard let historyEnd, historyEnd >= 0, submittedAt?.isFinite == true, knownIDs.count <= Self.maximumKnownIDs else {
            return false
        }
        return true
    }

    func edited(composerText: String, attachmentOnlyText: String) -> ChatQueuedTurn? {
        guard lifecycle.phase == .queued else { return nil }
        let typed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty || !attachmentNames.isEmpty else { return nil }
        var next = self
        next.composerText = composerText
        next.text = typed.isEmpty ? attachmentOnlyText : typed
        next.origin = typed.isEmpty ? .systemPlaceholder : .userInput
        next.historyEnd = nil
        next.knownIDs = []
        next.steerRunID = nil
        next.terminalStatus = nil
        next.terminalAllowsEmptyReply = nil
        next.commandAllowsEmptyReply = nil
        next.lifecycle = MessageLifecycleRecord(
            phase: .queued,
            submissionKey: RunSubmissionIdentity.make())
        return next
    }

    func resolution(in snapshot: ChatSnapshot) -> PendingReconcileResult {
        resolution(in: [snapshot])
    }

    func resolution(in pages: [ChatSnapshot]) -> PendingReconcileResult {
        let result = DeliveryReconciliationPolicy.resolve(
            text: text, attachments: attachments, historyEnd: historyEnd, knownIDs: knownIDs, pages: pages)
        return result
    }

    private static func phase(for delivery: ChatQueuedDelivery) -> MessageLifecyclePhase {
        switch delivery {
        case .waiting: .queued
        case .submitting: .submitting
        case .uncertain: .ambiguous
        case .accepted: .accepted
        }
    }

}

/// The on-disk vocabulary from earlier builds. Runtime code uses
/// `MessageLifecyclePhase` directly and only translates at this boundary.
private enum StoredOutboxState: String, Equatable, Sendable {
    case queued
    case sending
    case sent
    case failed
    case unknown

    init(phase: MessageLifecyclePhase) {
        switch phase {
        case .queued: self = .queued
        case .submitting: self = .sending
        case .accepted, .delivered: self = .sent
        case .ambiguous: self = .unknown
        case .rejected: self = .failed
        }
    }

    var phase: MessageLifecyclePhase {
        switch self {
        case .queued: .queued
        case .sending: .submitting
        case .sent: .accepted
        case .failed: .rejected
        case .unknown: .ambiguous
        }
    }
}

enum DeliveryReconciliationPolicy {
    static func resolve(
        text: String,
        attachments: [ChatAttachmentPayload],
        historyEnd: Int?,
        knownIDs: Set<String>,
        snapshot: ChatSnapshot
    ) -> PendingReconcileResult {
        resolve(text: text, attachments: attachments, historyEnd: historyEnd, knownIDs: knownIDs, pages: [snapshot])
    }

    static func resolve(
        text: String,
        attachments: [ChatAttachmentPayload],
        historyEnd: Int?,
        knownIDs: Set<String>,
        pages: [ChatSnapshot]
    ) -> PendingReconcileResult {
        guard let historyEnd, historyEnd >= 0, let newest = pages.first, let oldest = pages.last,
              oldest.olderOffset <= historyEnd, newest.rawMessageEndIndex >= historyEnd
        else { return .failed }
        let pagesAgree = pages.enumerated().allSatisfy { index, page in
            guard page.sessionID == newest.sessionID, !page.readOnly, page.activeRunEvidence == .absent else {
                return false
            }
            guard index > 0 else { return true }
            let later = pages[index - 1]
            return page.rawMessageEndIndex == later.olderOffset && page.olderOffset < later.olderOffset
        }
        guard pagesAgree else { return .failed }
        let newer = pages.reversed().flatMap(\.messages).filter {
            $0.role == "user" && ($0.sourceIndex ?? -1) >= historyEnd
                && !knownIDs.contains($0.id) && ChatBackgroundEnvelope.userBody($0) == nil
        }
        if newer.isEmpty { return .absent }
        guard newer.count == 1, let only = newer.first else { return .failed }
        let expected = Set(attachments.map(\.path))
        return only.content.trimmingCharacters(in: .whitespacesAndNewlines) == text
            && expected.isSubset(of: Set(only.attachmentPaths)) ? .delivered : .failed
    }
}

/// Decoder-only vocabulary from the pre-V13 queue schema.
enum ChatQueuedDelivery: String, Equatable {
    case waiting, submitting, uncertain, accepted

    var statusLabel: String? {
        switch self {
        case .waiting: nil
        case .submitting: "正在提交"
        case .uncertain: "发送结果未确认"
        case .accepted: "已提交，等待回复"
        }
    }
}

struct ChatQueueStatus: Equatable {
    let waiting: Int
    let submitting: Int
    let checking: Int
    let retryable: Int
    let accepted: Int

    var uncertain: Int { checking + retryable }
    var total: Int { waiting + submitting + checking + retryable + accepted }
    var needsAttention: Bool { checking > 0 || retryable > 0 }
    var isEmpty: Bool { total == 0 }

    init(turns: [ChatQueuedTurn]) {
        waiting = turns.filter { $0.state == .queued }.count
        submitting = turns.filter { $0.state == .submitting }.count
        checking = turns.filter { $0.userStatus == .checking }.count
        retryable = turns.filter { $0.userStatus == .retryable }.count
        accepted = turns.filter { $0.state == .accepted || $0.state == .delivered }.count
    }

    private var parts: [String] {
        [(waiting, "条待发送"), (submitting, "条发送中"), (checking, "条正在确认结果"),
         (retryable, "条未发送"), (accepted, "条已受理")]
            .filter { $0.0 > 0 }
            .map { "\($0.0) \($0.1)" }
    }

    var summary: String { parts.isEmpty ? "队列为空" : parts.joined(separator: " · ") }

    var compactSummary: String {
        if checking > 0 { return "\(total) 条 · \(checking) 条正在确认结果" }
        if retryable > 0 { return "\(total) 条 · \(retryable) 条未发送" }
        if submitting > 0 { return "\(total) 条 · \(submitting) 条发送中" }
        if accepted > 0 { return "\(total) 条 · \(accepted) 条已受理" }
        return isEmpty ? "队列为空" : "\(total) 条待发送"
    }
}

enum ChatSendQueueCodec {
    static let storageVersion = 6

    static func encode(_ turns: [ChatQueuedTurn]) -> Data? {
        guard turns.count <= ChatQueuedTurn.maximumCount,
              hasUniqueIdentities(turns),
              turns.allSatisfy(valid)
        else { return nil }
        let root: [String: Any] = [
            "version": storageVersion,
            "items": turns.map(record),
        ]
        guard JSONSerialization.isValidJSONObject(root) else { return nil }
        return try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    static func decode(_ data: Data) -> [ChatQueuedTurn]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        guard let rawItems = root["items"] as? [[String: Any]] else {
            guard let legacy = decodeTurn(root, version: 1) else { return nil }
            var turn = legacy
            turn.admittedAt = turn.admittedAt ?? Date().timeIntervalSince1970
            turn.submissionKey = turn.submissionKey ?? RunSubmissionIdentity.make()
            return [turn]
        }
        guard let rawVersion = root["version"] as? NSNumber,
              (2...storageVersion).contains(rawVersion.intValue),
              rawItems.count <= ChatQueuedTurn.maximumCount
        else { return nil }
        let decoded = rawItems.compactMap { decodeTurn($0, version: rawVersion.intValue) }
        guard decoded.count == rawItems.count, hasUniqueIdentities(decoded) else { return nil }
        return decoded
    }

    private static func hasUniqueIdentities(_ turns: [ChatQueuedTurn]) -> Bool {
        let keys = turns.compactMap(\.submissionKey)
        let runs = turns.compactMap(\.acceptedRunID)
        let stagedIDs = turns.flatMap { $0.stagedAttachments.map(\.id) }
        return Set(turns.map(\.id)).count == turns.count
            && Set(keys).count == keys.count
            && Set(runs).count == runs.count
            && Set(stagedIDs).count == stagedIDs.count
    }

    private static func valid(_ turn: ChatQueuedTurn) -> Bool {
        guard !turn.text.isEmpty,
              !turn.id.isEmpty,
              turn.knownIDs.count <= ChatQueuedTurn.maximumKnownIDs,
              turn.lifecycle.isValid
        else { return false }
        if !turn.stagedAttachments.isEmpty {
            guard turn.state == .queued, turn.submittedAt == nil, turn.attachments.isEmpty,
                  turn.stagedAttachments.count <= 8,
                  turn.stagedAttachments.allSatisfy({ !$0.name.isEmpty })
            else { return false }
        }
        switch turn.state {
        case .queued, .submitting, .accepted, .ambiguous, .rejected, .delivered:
            return true
        }
    }

    private static func record(_ turn: ChatQueuedTurn) -> [String: Any] {
        var value: [String: Any] = [
            "id": turn.id,
            "text": turn.text,
            "composer_text": turn.composerText,
            "state": StoredOutboxState(phase: turn.state).rawValue,
            "delivery": turn.delivery.rawValue,
            "attachments": turn.attachments.map(\.jsonObject),
            "system_placeholder": turn.origin == .systemPlaceholder,
            "automatic_after_stream_id": turn.automaticAfterStreamID ?? NSNull(),
            "history_end": turn.historyEnd ?? NSNull(),
            "known_ids": turn.knownIDs.sorted(),
            "submitted_at": turn.submittedAt ?? NSNull(),
        ]
        if !turn.stagedAttachments.isEmpty {
            value["staged_attachments"] = turn.stagedAttachments.map { ["id": $0.id.uuidString, "name": $0.name] }
        }
        if let key = turn.submissionKey { value["submission_key"] = key }
        if let attempts = turn.keyedReplayAttempts { value["attempts"] = attempts }
        if let run = turn.steerRunID { value["steer_run_id"] = run }
        if let run = turn.acceptedRunID { value["run_id"] = run }
        if let admitted = turn.admittedAt {
            value["created_at"] = admitted
            value["reasoning_effort"] = turn.admittedReasoningEffort as Any? ?? NSNull()
        }
        if let status = turn.terminalStatus { value["terminal_status"] = status.rawValue }
        if let allows = turn.terminalAllowsEmptyReply { value["terminal_allows_empty_reply"] = allows }
        if let allows = turn.commandAllowsEmptyReply { value["command_allows_empty_reply"] = allows }
        return value
    }

    private static func decodeTurn(_ object: [String: Any], version: Int) -> ChatQueuedTurn? {
        guard let text = object["text"] as? String, !text.isEmpty,
              let composerText = object["composer_text"] as? String,
              let refs = object["attachments"] as? [[String: Any]]
        else { return nil }
        let attachments = refs.compactMap { ref -> ChatAttachmentPayload? in
            guard let name = ref["name"] as? String,
                  let path = ref["path"] as? String, !path.isEmpty,
                  let mime = ref["mime"] as? String,
                  let size = ref["size"] as? Int, size >= 0,
                  let isImage = ref["is_image"] as? Bool
            else { return nil }
            return ChatAttachmentPayload(name: name, path: path, mime: mime, size: size, isImage: isImage)
        }
        guard attachments.count == refs.count else { return nil }

        let id = (object["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString
        let automatic = (object["automatic_after_stream_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let legacyDelivery: ChatQueuedDelivery
        if let raw = object["delivery"] {
            guard let name = raw as? String, let parsed = ChatQueuedDelivery(rawValue: name) else { return nil }
            legacyDelivery = parsed
        } else {
            guard version < 3 else { return nil }
            legacyDelivery = .waiting
        }

        let historyEnd: Int?
        let knownIDs: Set<String>
        let submittedAt: Double?
        if version < 4 {
            historyEnd = nil
            knownIDs = []
            submittedAt = nil
        } else {
            if object["history_end"] is NSNull {
                historyEnd = nil
            } else if let value = object["history_end"] as? Int, value >= 0 {
                historyEnd = value
            } else {
                return nil
            }
            guard let rawKnownIDs = object["known_ids"] as? [String],
                  rawKnownIDs.allSatisfy({ !$0.isEmpty }),
                  rawKnownIDs.count <= ChatQueuedTurn.maximumKnownIDs,
                  Set(rawKnownIDs).count == rawKnownIDs.count
            else { return nil }
            knownIDs = Set(rawKnownIDs)
            if object["submitted_at"] is NSNull {
                submittedAt = nil
            } else if let value = object["submitted_at"] as? Double, value.isFinite, value > 0 {
                submittedAt = value
            } else {
                return nil
            }
        }

        let submissionKey: String?
        if let raw = object["submission_key"] {
            guard let key = raw as? String,
                  !key.isEmpty,
                  key.utf8.count <= 255,
                  key.utf8.allSatisfy({ (33...126).contains($0) })
            else { return nil }
            submissionKey = key
        } else {
            submissionKey = nil
        }

        let admittedAt: Double?
        let reasoningEffort: String?
        if let raw = object["created_at"] ?? object["admitted_at"] {
            guard let time = raw as? Double, time.isFinite, time > 0 else { return nil }
            admittedAt = time
            if let rawEffort = object["reasoning_effort"] ?? object["admitted_reasoning_effort"] {
                if rawEffort is NSNull {
                    reasoningEffort = nil
                } else if let effort = rawEffort as? String, ReasoningEffortPolicy.allowed(effort) {
                    reasoningEffort = effort
                } else {
                    return nil
                }
            } else {
                reasoningEffort = nil
            }
        } else {
            admittedAt = nil
            reasoningEffort = nil
        }

        let steerRunID: String?
        if let raw = object["steer_run_id"] {
            guard let run = raw as? String, !run.isEmpty, attachments.isEmpty, submissionKey == nil else {
                return nil
            }
            steerRunID = run
        } else {
            steerRunID = nil
        }

        let acceptedRunID: String?
        if let raw = object["run_id"] ?? object["accepted_run_id"] {
            guard let run = raw as? String, !run.isEmpty else { return nil }
            acceptedRunID = run
        } else {
            acceptedRunID = nil
        }

        let attempts: Int?
        if let raw = object["attempts"] ?? object["keyed_replay_attempts"] {
            guard let value = raw as? Int, value >= 0, value <= 99 else { return nil }
            attempts = value
        } else {
            attempts = nil
        }

        let staged: [OutboxAttachmentReference]
        if let raw = object["staged_attachments"] {
            guard version >= 5, let rows = raw as? [[String: String]],
                  !rows.isEmpty, rows.count <= 8,
                  legacyDelivery == .waiting, submittedAt == nil, admittedAt != nil,
                  steerRunID == nil, acceptedRunID == nil, attachments.isEmpty
            else { return nil }
            staged = rows.compactMap { row in
                guard let rawID = row["id"], let id = UUID(uuidString: rawID), let name = row["name"], !name.isEmpty else {
                    return nil
                }
                return OutboxAttachmentReference(id: id, name: name)
            }
            guard staged.count == rows.count, Set(staged.map(\.id)).count == staged.count else { return nil }
        } else {
            staged = []
        }

        let state: MessageLifecyclePhase
        if let raw = object["state"] as? String, let parsed = StoredOutboxState(rawValue: raw) {
            state = parsed.phase
        } else {
            switch legacyDelivery {
            case .waiting: state = .queued
            case .submitting, .uncertain: state = .ambiguous
            case .accepted: state = .accepted
            }
        }

        let terminalStatus = (object["terminal_status"] as? String).flatMap(RunTerminalStatus.init(rawValue:))
        let terminalAllowsEmptyReply = object["terminal_allows_empty_reply"] as? Bool
        let commandAllowsEmptyReply = object["command_allows_empty_reply"] as? Bool
        var turn = ChatQueuedTurn(
            id: id,
            text: text,
            attachments: attachments,
            composerText: composerText,
            origin: object["system_placeholder"] as? Bool == true ? .systemPlaceholder : .userInput,
            automaticAfterStreamID: automatic,
            delivery: legacyDelivery,
            historyEnd: historyEnd,
            knownIDs: knownIDs,
            submittedAt: submittedAt,
            submissionKey: submissionKey,
            admittedAt: admittedAt,
            admittedReasoningEffort: reasoningEffort,
            steerRunID: steerRunID,
            acceptedRunID: acceptedRunID,
            keyedReplayAttempts: attempts,
            stagedAttachments: staged)
        turn.state = state
        turn.terminalStatus = terminalStatus
        turn.terminalAllowsEmptyReply = terminalAllowsEmptyReply
        turn.commandAllowsEmptyReply = commandAllowsEmptyReply
        return turn
    }
}

enum ChatQueueDispatchPlan: Equatable {
    case blocked
    case admissionRequired(index: Int)
    case dispatch(index: Int)
    case reconcile(index: Int)

    static func make(
        turns: [ChatQueuedTurn],
        completedStreamID: String?,
        paused: Bool,
        editing: Bool = false,
        deferKeyedPredecessors: Bool = false
    ) -> Self {
        guard !editing, !paused, !turns.isEmpty else { return .blocked }
        guard !turns.contains(where: { $0.state == .submitting }) else { return .blocked }
        guard let index = turns.firstIndex(where: { $0.state == .queued }) else { return .blocked }
        return .dispatch(index: index)
    }
}

enum ChatQueueOrdering {
    static func prioritize(_ turns: [ChatQueuedTurn]) -> [ChatQueuedTurn] {
        turns
    }

    static func move(_ turns: [ChatQueuedTurn], fromOffsets: IndexSet, toOffset: Int) -> [ChatQueuedTurn] {
        guard !fromOffsets.isEmpty,
              turns.count <= ChatQueuedTurn.maximumCount,
              fromOffsets.allSatisfy({ turns.indices.contains($0) })
        else { return turns }
        let offsets = fromOffsets.sorted()
        let moving = offsets.map { turns[$0] }
        var next = turns
        for index in offsets.reversed() { next.remove(at: index) }
        let insertion = min(next.count, max(0, toOffset - fromOffsets.filter { $0 < toOffset }.count))
        next.insert(contentsOf: moving, at: insertion)
        return next
    }
}
