import Foundation

/// A complete turn waiting behind the active response.
///
/// The attachment payload is retained until the turn is actually submitted.
/// Persisted records use the same JSON shape as the old single-slot queue, so
/// an update can recover a queue written by build117 without turning an image
/// message into a text-only placeholder.
/// Pure UI exit policy, testable without presenting a UIKit sheet.
enum QueueEditorExitPolicy {
    static func needsDiscardConfirmation(editingID: String?,
                                         original: String, current: String) -> Bool {
        editingID != nil && original != current
    }
}

struct OutboxAttachmentReference: Equatable, Codable, Sendable {
    let id: UUID
    let name: String
}

/// Queue delivery may start only from a durable local admission. Records from
/// builds that predate admission remain readable, but require an explicit
/// atomic migration before they can create a PendingSend or POST.
enum ChatQueuedAdmission: Equatable {
    case admitted(at: Double, reasoningEffort: String?)
    case legacyRestored

    var isAdmitted: Bool {
        if case .admitted = self { return true }
        return false
    }
}

struct ChatQueuedTurn: Identifiable, Equatable {
    static let maximumCount = 20
    /// Only IDs newer than the saved history boundary matter for recovery.
    /// A long transcript must not turn one queue record into an unbounded blob.
    static let maximumKnownIDs = 256

    let id: String
    var text: String
    var attachments: [ChatAttachmentPayload]
    var composerText: String
    var origin: ChatSendOrigin
    /// The stream after which this turn may be dispatched automatically.
    /// `nil` means a restored/manual turn and prevents an unrelated completion
    /// from sending it.
    var automaticAfterStreamID: String?
    /// Local dispatch state. A turn remains persisted until the server accepts
    /// its POST; an interrupted submission is never silently dropped.
    var delivery: ChatQueuedDelivery
    /// Authoritative history boundary captured immediately before POST. These
    /// three fields are the evidence used after a process restart: only rows
    /// after this boundary, absent from `knownIDs`, can prove that the turn
    /// reached the server. Version 2/3 records have no boundary and therefore
    /// remain fail-closed until the user explicitly discards them.
    var historyEnd: Int?
    var knownIDs: Set<String>
    var submittedAt: Double?
    /// Persisted before POST; optional in older version-4 records.
    var submissionKey: String?
    /// New message admissions freeze request options before any network work.
    /// nil identifies a pre-migration record whose options were not captured.
    var admittedAt: Double?
    var admittedReasoningEffort: String?
    /// Non-nil denotes a steer receipt, not an ordinary Run submission.
    var steerRunID: String?
    /// A server-side FIFO admission, independent of the currently displayed Run.
    var acceptedRunID: String?
    /// Number of durable, same-key replays attempted for an ambiguous POST.
    /// Optional so queue records created before keyed recovery still decode.
    var keyedReplayAttempts: Int? = nil
    /// Immutable local attachment identities; bytes live in a protected stage.
    var stagedAttachments: [OutboxAttachmentReference] = []

    var attachmentNames: [String] { attachments.map(\.name) + stagedAttachments.map(\.name) }

    init(id: String = "queued-" + UUID().uuidString, text: String,
         attachments: [ChatAttachmentPayload], composerText: String,
         origin: ChatSendOrigin, automaticAfterStreamID: String?,
         delivery: ChatQueuedDelivery = .waiting,
         historyEnd: Int? = nil, knownIDs: Set<String> = [],
         submittedAt: Double? = nil, submissionKey: String? = nil,
         admittedAt: Double? = nil, admittedReasoningEffort: String? = nil,
         steerRunID: String? = nil, acceptedRunID: String? = nil,
         keyedReplayAttempts: Int? = nil,
         stagedAttachments: [OutboxAttachmentReference] = []) {
        self.id = id
        self.text = text
        self.attachments = attachments
        self.composerText = composerText
        self.origin = origin
        self.automaticAfterStreamID = automaticAfterStreamID
        self.delivery = delivery
        self.historyEnd = historyEnd
        self.knownIDs = knownIDs
        self.submittedAt = submittedAt
        self.submissionKey = submissionKey
        self.admittedAt = admittedAt
        self.admittedReasoningEffort = admittedReasoningEffort
        self.steerRunID = steerRunID
        self.acceptedRunID = acceptedRunID
        self.keyedReplayAttempts = keyedReplayAttempts
        self.stagedAttachments = stagedAttachments
    }

    var isWaiting: Bool { delivery == .waiting }
    var admission: ChatQueuedAdmission {
        guard let admittedAt else { return .legacyRestored }
        return .admitted(at: admittedAt, reasoningEffort: admittedReasoningEffort)
    }
    var requiresAdmissionMigration: Bool {
        isWaiting && !admission.isAdmitted && submittedAt == nil &&
            steerRunID == nil && acceptedRunID == nil
    }

    /// In-place editing retains identity, attachments, ordering and the
    /// original stream gate. No change is allowed to an uncertain POST.
    func edited(composerText: String, attachmentOnlyText: String) -> ChatQueuedTurn? {
        guard isWaiting else { return nil }
        let typed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty || !attachmentNames.isEmpty else { return nil }
        var next = self
        next.composerText = composerText
        next.text = typed.isEmpty ? attachmentOnlyText : typed
        next.origin = typed.isEmpty ? .systemPlaceholder : .userInput
        next.historyEnd = nil
        next.knownIDs = []
        next.submittedAt = nil
        next.submissionKey = nil
        return next
    }

    /// A restored or interrupted submission cannot be resent automatically.
    var needsReconcile: Bool { delivery == .uncertain || delivery == .submitting }

    var summary: String {
        let filenames = attachmentNames.joined(separator: "、")
        return filenames.isEmpty ? text : "\(text)\n附件：\(filenames)"
    }

    var hasRecoveryEvidence: Bool {
        guard let historyEnd, historyEnd >= 0, submittedAt?.isFinite == true,
              knownIDs.count <= Self.maximumKnownIDs else { return false }
        return true
    }

    /// Resolve a restored in-flight turn against an authoritative history
    /// window. A unique matching user row proves delivery. Absence is only
    /// accepted when the window covers the saved boundary, contains no other
    /// new user row, and has no active server run.
    func resolution(in snapshot: ChatSnapshot) -> PendingReconcileResult {
        resolution(in: [snapshot])
    }

    func resolution(in pages: [ChatSnapshot]) -> PendingReconcileResult {
        let result = DeliveryReconciliationPolicy.resolve(
            text: text, attachments: attachments, historyEnd: historyEnd,
            knownIDs: knownIDs, pages: pages)
        // Keyed uncertain queue records require the same pending-delivery
        // and execution recovery path as direct sends, not a separate exit.
        return submissionKey != nil ? .failed : result
    }
}

/// One conservative history reconciliation policy for manual and queued POSTs.
/// Without a server-issued receipt, multiple new user rows are ambiguous even
/// when only one echoes our text. Never unlock automatic resend on ambiguity.
enum DeliveryReconciliationPolicy {
    static func resolve(text: String, attachments: [ChatAttachmentPayload],
                        historyEnd: Int?, knownIDs: Set<String>,
                        snapshot: ChatSnapshot) -> PendingReconcileResult {
        resolve(text: text, attachments: attachments, historyEnd: historyEnd,
                knownIDs: knownIDs, pages: [snapshot])
    }

    /// A bounded, contiguous read-only history window, newest page first.
    /// A partial page must never prove that a POST was absent.
    static func resolve(text: String, attachments: [ChatAttachmentPayload],
                        historyEnd: Int?, knownIDs: Set<String>,
                        pages: [ChatSnapshot]) -> PendingReconcileResult {
        guard let historyEnd, historyEnd >= 0,
              let newest = pages.first, let oldest = pages.last,
              oldest.olderOffset <= historyEnd,
              newest.rawMessageEndIndex >= historyEnd else { return .failed }
        for index in pages.indices {
            let page = pages[index]
            guard page.sessionID == newest.sessionID,
                  !page.readOnly, page.activeRunEvidence == .absent else { return .failed }
            if index > 0 {
                let later = pages[index - 1]
                guard page.rawMessageEndIndex == later.olderOffset,
                      page.olderOffset < later.olderOffset else { return .failed }
            }
        }
        let newer = pages.reversed().flatMap(\.messages).filter {
            $0.role == "user" && ($0.sourceIndex ?? -1) >= historyEnd
                && !knownIDs.contains($0.id)
                && ChatBackgroundEnvelope.userBody($0) == nil
        }
        if newer.count == 1, let only = newer.first {
            let expected = Set(attachments.map(\.path))
            if only.content.trimmingCharacters(in: .whitespacesAndNewlines) == text,
               expected.isSubset(of: Set(only.attachmentPaths)) {
                return .delivered
            }
        }
        // Absence is a much stronger assertion than not finding a row in the
        // newest page. Require a complete suffix and a stable final head.
        if newer.isEmpty { return .absent }
        return .failed
    }
}

/// Delivery state is local-only. It never grants permission to resend; an
/// uncertain turn must be reconciled or discarded explicitly.
enum ChatQueuedDelivery: String, Equatable {
    case waiting
    case submitting
    case uncertain
    case accepted

    var statusLabel: String? {
        switch self {
        case .waiting: nil
        case .submitting: "正在提交"
        case .uncertain: "发送结果未确认"
        case .accepted: "已提交，等待回复"
        }
    }
}

/// One queue summary shared by the composer, manager and recovery center.
/// Status is derived from every turn so warning colour and copy cannot drift.
struct ChatQueueStatus: Equatable {
    let waiting: Int
    let submitting: Int
    let uncertain: Int
    let accepted: Int

    var total: Int { waiting + submitting + uncertain + accepted }
    var needsAttention: Bool { uncertain > 0 }
    var isEmpty: Bool { total == 0 }

    init(turns: [ChatQueuedTurn]) {
        var waiting = 0
        var submitting = 0
        var uncertain = 0
        var accepted = 0
        for turn in turns {
            switch turn.delivery {
            case .waiting: waiting += 1
            case .submitting: submitting += 1
            case .uncertain: uncertain += 1
            case .accepted: accepted += 1
            }
        }
        self.waiting = waiting
        self.submitting = submitting
        self.uncertain = uncertain
        self.accepted = accepted
    }

    var summary: String {
        guard !isEmpty else { return "队列为空" }
        var parts: [String] = []
        if waiting > 0 { parts.append("\(waiting) 条待发送") }
        if submitting > 0 { parts.append("\(submitting) 条正在提交") }
        if uncertain > 0 { parts.append("\(uncertain) 条发送结果未确认") }
        if accepted > 0 { parts.append("\(accepted) 条已提交，等待回复") }
        return parts.joined(separator: " · ")
    }

    var compactSummary: String {
        guard !isEmpty else { return "队列为空" }
        if uncertain > 0 {
            return "\(total) 条 · \(uncertain) 条发送结果未确认"
        }
        if submitting > 0 {
            return "\(total) 条 · \(submitting) 条正在提交"
        }
        if accepted > 0 { return "\(total) 条 · \(accepted) 条已提交，等待回复" }
        return "\(total) 条待发送"
    }
}

/// Versioned encoding for the multi-turn queue.
///
/// Version 1 is the build117 single-object shape. Version 2 is the build119
/// multi-turn shape. Version 3 added delivery state. Version 4 adds the
/// pre-POST history boundary, known IDs and submission time so a queue restored
/// after process termination can be reconciled before it is ever resent.
/// Malformed records are rejected as a whole instead of silently dropping only
/// some attachment references.
enum ChatSendQueueCodec {
    static let storageVersion = 5

    /// An Outbox row, submission key, and accepted Run each identify one
    /// distinct message. Reject collisions before saving or restoring; do not
    /// silently select one row or permit a second adoption of the same Run.
    private static func hasUniqueIdentities(_ turns: [ChatQueuedTurn]) -> Bool {
        let keys = turns.compactMap(\.submissionKey)
        let runs = turns.compactMap(\.acceptedRunID)
        let stagedIDs = turns.flatMap { $0.stagedAttachments.map(\.id) }
        return Set(stagedIDs).count == stagedIDs.count &&
            Set(turns.map(\.id)).count == turns.count &&
            Set(keys).count == keys.count && Set(runs).count == runs.count
    }

    static func encode(_ turns: [ChatQueuedTurn]) -> Data? {
        guard turns.count <= ChatQueuedTurn.maximumCount,
              hasUniqueIdentities(turns), turns.allSatisfy({ turn in
                  turn.stagedAttachments.isEmpty || (turn.isWaiting && turn.submittedAt == nil &&
                      turn.admittedAt != nil && turn.steerRunID == nil && turn.acceptedRunID == nil &&
                      turn.attachments.isEmpty && turn.stagedAttachments.count <= 8 &&
                      turn.stagedAttachments.allSatisfy { !$0.name.isEmpty })
              }) else { return nil }
        let records = turns.map(record)
        guard JSONSerialization.isValidJSONObject(records) else { return nil }
        // Old readers must reject, rather than silently omit, staged files.
        let version = turns.contains { !$0.stagedAttachments.isEmpty } ? storageVersion : 4
        let root: [String: Any] = ["version": version, "items": records]
        guard JSONSerialization.isValidJSONObject(root) else { return nil }
        return try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    static func decode(_ data: Data) -> [ChatQueuedTurn]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        if let rawItems = root["items"] as? [[String: Any]] {
            guard let rawVersion = root["version"] as? NSNumber,
                  (2...storageVersion).contains(rawVersion.intValue),
                  rawItems.count <= ChatQueuedTurn.maximumCount else { return nil }
            let version = rawVersion.intValue
            let decoded = rawItems.compactMap { decodeTurn($0, version: version) }
            guard decoded.count == rawItems.count else { return nil }
            guard hasUniqueIdentities(decoded) else { return nil }
            return decoded
        }
        // build117 persisted one turn without a version wrapper.
        guard let legacy = decodeTurn(root, version: 1) else { return nil }
        return [ChatQueuedTurn(id: "legacy-queued-turn", text: legacy.text,
                               attachments: legacy.attachments,
                               composerText: legacy.composerText,
                               origin: legacy.origin,
                               automaticAfterStreamID: nil)]
    }

    private static func record(_ turn: ChatQueuedTurn) -> [String: Any] {
        var value: [String: Any] = ["id": turn.id, "text": turn.text, "composer_text": turn.composerText,
         "delivery": turn.delivery.rawValue,
         "attachments": turn.attachments.map(\.jsonObject),
         "system_placeholder": turn.origin == .systemPlaceholder,
         "automatic_after_stream_id": turn.automaticAfterStreamID ?? NSNull(),
         "history_end": turn.historyEnd ?? NSNull(),
         "known_ids": turn.knownIDs.sorted(),
         "submitted_at": turn.submittedAt ?? NSNull()]
        if !turn.stagedAttachments.isEmpty {
            value["staged_attachments"] = turn.stagedAttachments.map { ["id": $0.id.uuidString, "name": $0.name] }
        }
        if let key = turn.submissionKey { value["submission_key"] = key }
        if let attempts = turn.keyedReplayAttempts { value["keyed_replay_attempts"] = attempts }
        if let run = turn.steerRunID { value["steer_run_id"] = run }
        if let run = turn.acceptedRunID { value["accepted_run_id"] = run }
        if let admitted = turn.admittedAt {
            value["admitted_at"] = admitted
            value["admitted_reasoning_effort"] = turn.admittedReasoningEffort as Any? ?? NSNull()
        }
        return value
    }

    private static func decodeTurn(_ object: [String: Any], version: Int) -> ChatQueuedTurn? {
        guard let text = object["text"] as? String, !text.isEmpty,
              let composerText = object["composer_text"] as? String,
              let refs = object["attachments"] as? [[String: Any]] else { return nil }
        let attachments = refs.compactMap { ref -> ChatAttachmentPayload? in
            guard let name = ref["name"] as? String,
                  let path = ref["path"] as? String, !path.isEmpty,
                  let mime = ref["mime"] as? String,
                  let size = ref["size"] as? Int, size >= 0,
                  let isImage = ref["is_image"] as? Bool else { return nil }
            return ChatAttachmentPayload(name: name, path: path, mime: mime,
                                         size: size, isImage: isImage)
        }
        guard attachments.count == refs.count else { return nil }
        let id = (object["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? "queued-" + UUID().uuidString
        let automatic = (object["automatic_after_stream_id"] as? String)
            .flatMap { $0.isEmpty ? nil : $0 }
        // Version 2 had no delivery field. A process cannot have restored an
        // actually in-flight turn there, so `.waiting` is the only safe default.
        let delivery: ChatQueuedDelivery
        if let raw = object["delivery"] {
            guard let name = raw as? String, let parsed = ChatQueuedDelivery(rawValue: name) else { return nil }
            delivery = parsed
        } else {
            guard version < 3 else { return nil }
            delivery = .waiting
        }
        let historyEnd: Int?
        let knownIDs: Set<String>
        let submittedAt: Double?
        if version >= 4 {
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
                  Set(rawKnownIDs).count == rawKnownIDs.count else { return nil }
            knownIDs = Set(rawKnownIDs)
            if object["submitted_at"] is NSNull {
                submittedAt = nil
            } else if let value = object["submitted_at"] as? Double, value.isFinite, value > 0 {
                submittedAt = value
            } else {
                return nil
            }
        } else {
            historyEnd = nil
            knownIDs = []
            submittedAt = nil
        }
        let submissionKey: String?
        if let raw = object["submission_key"] {
            guard let key = raw as? String, !key.isEmpty, key.utf8.count <= 255,
                  key.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
            submissionKey = key
        } else { submissionKey = nil }
        let admittedAt: Double?
        let admittedReasoningEffort: String?
        if let raw = object["admitted_at"] {
            guard let time = raw as? Double, time.isFinite, time > 0 else { return nil }
            admittedAt = time
            if object["admitted_reasoning_effort"] is NSNull {
                admittedReasoningEffort = nil
            } else if let effort = object["admitted_reasoning_effort"] as? String,
                      ReasoningEffortPolicy.allowed(effort) {
                admittedReasoningEffort = effort
            } else { return nil }
        } else {
            guard object["admitted_reasoning_effort"] == nil else { return nil }
            admittedAt = nil
            admittedReasoningEffort = nil
        }
        let steerRunID: String?
        if let raw = object["steer_run_id"] {
            guard let run = raw as? String, !run.isEmpty, delivery != .waiting,
                  attachments.isEmpty, submissionKey == nil, admittedAt != nil else { return nil }
            steerRunID = run
        } else { steerRunID = nil }
        let acceptedRunID: String?
        if let raw = object["accepted_run_id"] {
            guard let run = raw as? String, !run.isEmpty, delivery == .accepted,
                  submissionKey != nil, submittedAt != nil, admittedAt != nil,
                  steerRunID == nil else { return nil }
            acceptedRunID = run
        } else {
            guard delivery != .accepted else { return nil }
            acceptedRunID = nil
        }
        let keyedReplayAttempts: Int?
        if let raw = object["keyed_replay_attempts"] {
            // A replay writes its budget before entering submitting.
            // Cold restore keeps that budget and marks delivery uncertain.
            guard let attempts = raw as? Int, (0...2).contains(attempts),
                  delivery == .uncertain || delivery == .submitting,
                  submissionKey != nil, submittedAt != nil else {
                return nil
            }
            keyedReplayAttempts = attempts
        } else {
            keyedReplayAttempts = nil
        }
        let staged: [OutboxAttachmentReference]
        if let raw = object["staged_attachments"] {
            guard version >= 5, let rows = raw as? [[String: String]], !rows.isEmpty,
                  rows.count <= 8, delivery == .waiting, submittedAt == nil,
                  admittedAt != nil, steerRunID == nil, acceptedRunID == nil,
                  attachments.isEmpty else { return nil }
            staged = rows.compactMap { row in
                guard let rawID = row["id"], let id = UUID(uuidString: rawID),
                      let name = row["name"], !name.isEmpty else { return nil }
                return OutboxAttachmentReference(id: id, name: name)
            }
            guard staged.count == rows.count, Set(staged.map(\.id)).count == staged.count else { return nil }
        } else { staged = [] }
        return ChatQueuedTurn(id: id, text: text, attachments: attachments,
                              composerText: composerText,
                              origin: object["system_placeholder"] as? Bool == true
                                  ? .systemPlaceholder : .userInput,
                              automaticAfterStreamID: automatic,
                              delivery: delivery, historyEnd: historyEnd,
                              knownIDs: knownIDs, submittedAt: submittedAt,
                              submissionKey: submissionKey, admittedAt: admittedAt,
                              admittedReasoningEffort: admittedReasoningEffort, steerRunID: steerRunID,
                              acceptedRunID: acceptedRunID,
                              keyedReplayAttempts: keyedReplayAttempts,
                              stagedAttachments: staged)
    }
}

/// Pure transition used by dispatch and persistence tests. Only a waiting turn
/// may start a POST, and only an accepted result removes it.
enum ChatQueueDispatchPlan: Equatable {
    case blocked
    case admissionRequired(index: Int)
    case dispatch(index: Int)
    case reconcile(index: Int)

    static func make(turns: [ChatQueuedTurn], completedStreamID: String?,
                     paused: Bool, editing: Bool = false,
                     deferKeyedPredecessors: Bool = false) -> Self {
        guard !editing, !turns.isEmpty else { return .blocked }
        if deferKeyedPredecessors {
            for (index, turn) in turns.enumerated() {
                switch turn.delivery {
                case .accepted, .uncertain:
                    continue
                case .submitting:
                    return .blocked
                case .waiting:
                    if turn.needsReconcile { return .reconcile(index: index) }
                    guard turn.isUnsubmittedAdmission else {
                        return .admissionRequired(index: index)
                    }
                    if completedStreamID != nil && paused { return .blocked }
                    if let completedStreamID,
                       turn.automaticAfterStreamID != completedStreamID { return .blocked }
                    return .dispatch(index: index)
                }
            }
            return .blocked
        }
        let first = turns[0]
        if first.needsReconcile { return .reconcile(index: 0) }
        guard first.delivery == .waiting else { return .blocked }
        guard first.isUnsubmittedAdmission else { return .admissionRequired(index: 0) }
        if completedStreamID != nil && paused { return .blocked }
        if let completedStreamID,
           first.automaticAfterStreamID != completedStreamID { return .blocked }
        return .dispatch(index: 0)
    }
}

/// Pure queue ordering used by the management sheet. SwiftUI's drag callback
/// reports insertion offsets against the pre-move array; normalizing that here
/// keeps the persisted queue deterministic and testable without UIKit.
enum ChatQueueOrdering {
    /// Reconciliation work must never sit behind ordinary queued text. The
    /// sort is stable within each state, preserving the user's chosen order.
    static func prioritize(_ turns: [ChatQueuedTurn]) -> [ChatQueuedTurn] {
        turns.enumerated().sorted { left, right in
            let leftPriority = priority(left.element.delivery)
            let rightPriority = priority(right.element.delivery)
            if leftPriority != rightPriority { return leftPriority < rightPriority }
            return left.offset < right.offset
        }.map(\.element)
    }

    private static func priority(_ delivery: ChatQueuedDelivery) -> Int {
        switch delivery {
        case .accepted: return 0
        case .uncertain: return 1
        case .submitting: return 2
        case .waiting: return 3
        }
    }

    static func move(_ turns: [ChatQueuedTurn], fromOffsets: IndexSet,
                     toOffset: Int) -> [ChatQueuedTurn] {
        guard !fromOffsets.isEmpty, turns.count <= ChatQueuedTurn.maximumCount,
              fromOffsets.allSatisfy({ turns.indices.contains($0) }) else { return turns }
        var next = turns
        let moving = fromOffsets.sorted().map { turns[$0] }
        for index in fromOffsets.sorted(by: >) {
            next.remove(at: index)
        }
        let removedBeforeTarget = fromOffsets.filter { $0 < toOffset }.count
        let insertion = min(next.count, max(0, toOffset - removedBeforeTarget))
        next.insert(contentsOf: moving, at: insertion)
        return next
    }
}
