import Foundation

/// The durable lifecycle of one user submission.
///
/// This type intentionally contains no presentation state. UI labels are
/// derived from these facts so an uncertain network result cannot become a
/// permanent session-level lock.
enum MessageLifecyclePhase: String, Codable, Equatable, Sendable {
    case queued
    case submitting
    case accepted
    case ambiguous
    case rejected
    case delivered

    var permitsNetworkSubmission: Bool { self == .queued }
    var protectsOriginalRequest: Bool {
        self == .submitting || self == .accepted || self == .ambiguous || self == .delivered
    }
    var canStartNewRequest: Bool { self == .queued || self == .rejected }
}

enum MessageLifecycleEvent: Equatable, Sendable {
    case begin(submissionKey: String, at: Double)
    case resumeExactRequest(at: Double)
    case accepted(runID: String)
    case ambiguous
    case rejected
    case delivered
    case retry(submissionKey: String, at: Double)
    case retryAfterProvenAbsence(submissionKey: String, at: Double)
}

struct MessageLifecycleRecord: Codable, Equatable, Sendable {
    private(set) var phase: MessageLifecyclePhase
    private(set) var submissionKey: String?
    private(set) var runID: String?
    private(set) var submittedAt: Double?
    private(set) var attemptCount: Int

    init(phase: MessageLifecyclePhase = .queued,
         submissionKey: String? = nil,
         runID: String? = nil,
         submittedAt: Double? = nil,
         attemptCount: Int = 0) {
        self.phase = phase
        self.submissionKey = submissionKey
        self.runID = runID
        self.submittedAt = submittedAt
        self.attemptCount = max(0, attemptCount)
    }

    mutating func apply(_ event: MessageLifecycleEvent) -> Bool {
        switch event {
        case .begin(let key, let time):
            guard phase.permitsNetworkSubmission,
                  SubmissionIdentity.isValid(key),
                  time.isFinite, time > 0 else { return false }
            phase = .submitting
            submissionKey = key
            submittedAt = time
            runID = nil
            attemptCount += 1
            return true

        case .resumeExactRequest(let time):
            guard phase == .ambiguous,
                  submissionKey.map(SubmissionIdentity.isValid) == true,
                  submittedAt?.isFinite == true,
                  time.isFinite, time > 0,
                  attemptCount < 3 else { return false }
            phase = .submitting
            attemptCount += 1
            return true

        case .accepted(let runID):
            guard phase == .submitting, !runID.isEmpty else { return false }
            phase = .accepted
            self.runID = runID
            return true

        case .ambiguous:
            guard phase == .submitting else { return false }
            phase = .ambiguous
            return true

        case .rejected:
            guard phase == .submitting else { return false }
            phase = .rejected
            runID = nil
            return true

        case .delivered:
            guard phase == .accepted || phase == .ambiguous else { return false }
            phase = .delivered
            return true

        case .retry(let key, let time):
            guard phase.canStartNewRequest,
                  SubmissionIdentity.isValid(key),
                  submissionKey != key,
                  time.isFinite, time > 0 else { return false }
            phase = .queued
            submissionKey = key
            submittedAt = nil
            runID = nil
            return true

        case .retryAfterProvenAbsence(let key, let time):
            guard phase == .ambiguous,
                  runID == nil,
                  SubmissionIdentity.isValid(key),
                  submissionKey != key,
                  time.isFinite, time > 0 else { return false }
            phase = .queued
            submissionKey = key
            submittedAt = nil
            runID = nil
            return true
        }
    }

    var isValid: Bool {
        switch phase {
        case .queued:
            return submittedAt == nil && runID == nil
        case .submitting, .rejected:
            return submissionKey.map(SubmissionIdentity.isValid) == true
                && submittedAt?.isFinite == true && runID == nil
        case .ambiguous:
            return submissionKey.map(SubmissionIdentity.isValid) == true
                && submittedAt?.isFinite == true
        case .accepted, .delivered:
            return submissionKey.map(SubmissionIdentity.isValid) == true
                && submittedAt?.isFinite == true && runID?.isEmpty == false
        }
    }
}

private enum SubmissionIdentity {
    static func isValid(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255
            && value.utf8.allSatisfy { (33...126).contains($0) }
    }
}

/// The reasons a user message cannot enter or leave the durable mailbox.
/// A failure in one fact never masquerades as a different state.
enum SendBlocker: Equatable, Sendable {
    case runtimeRetired
    case recoveryOnly
    case authentication
    case readOnly
    case suspended
    case draftStorage
    case mailboxStorage
    case attachmentPreparation
    case userPaused
}

enum DispatchBlocker: Equatable, Sendable {
    case sendBlocker(SendBlocker)
    case restartRecovery
    case activeControl
    case awaitingExactRunProof
}

struct SendAuthorization: Equatable, Sendable {
    let canAdmit: Bool
    let canDispatch: Bool
    let blocker: SendBlocker?
    let dispatchBlocker: DispatchBlocker?

    static func evaluate(
        runtimeRetired: Bool,
        recoveryOnly: Bool,
        authenticationRequired: Bool,
        readOnly: Bool,
        suspended: Bool,
        draftRecoveryUnreadable: Bool,
        queueRecoveryUnreadable: Bool,
        attachmentPreparation: Bool,
        userPaused: Bool,
        recoveryPaused: Bool,
        hasExactRecoveryProof: Bool
    ) -> Self {
        let admissionBlocker: SendBlocker?
        if runtimeRetired {
            admissionBlocker = .runtimeRetired
        } else if recoveryOnly {
            admissionBlocker = .recoveryOnly
        } else if authenticationRequired {
            admissionBlocker = .authentication
        } else if readOnly {
            admissionBlocker = .readOnly
        } else if suspended {
            admissionBlocker = .suspended
        } else if draftRecoveryUnreadable {
            admissionBlocker = .draftStorage
        } else if queueRecoveryUnreadable {
            admissionBlocker = .mailboxStorage
        } else {
            admissionBlocker = nil
        }

        let canAdmit = admissionBlocker == nil
        let dispatchBlocker: DispatchBlocker?
        if let admissionBlocker {
            dispatchBlocker = .sendBlocker(admissionBlocker)
        } else if attachmentPreparation {
            dispatchBlocker = .sendBlocker(.attachmentPreparation)
        } else if userPaused {
            dispatchBlocker = .sendBlocker(.userPaused)
        } else if recoveryPaused && !hasExactRecoveryProof {
            dispatchBlocker = .restartRecovery
        } else {
            dispatchBlocker = nil
        }
        return Self(canAdmit: canAdmit, canDispatch: canAdmit && dispatchBlocker == nil,
                    blocker: admissionBlocker, dispatchBlocker: dispatchBlocker)
    }
}

enum UserMessageStatus: Equatable, Sendable {
    case waiting
    case sending
    case accepted
    case checking
    case retryable
    case delivered

    init(phase: MessageLifecyclePhase) {
        switch phase {
        case .queued: self = .waiting
        case .submitting: self = .sending
        case .accepted: self = .accepted
        case .ambiguous: self = .checking
        case .rejected: self = .retryable
        case .delivered: self = .delivered
        }
    }

    var title: String {
        switch self {
        case .waiting: "待发送"
        case .sending: "发送中"
        case .accepted: "已受理"
        case .checking: "正在确认结果"
        case .retryable: "未发送，可重试"
        case .delivered: "已送达"
        }
    }

    var isAttention: Bool { self == .checking || self == .retryable }
}

extension UserMessageStatus {
    var deliveryState: ChatDeliveryState {
        switch self {
        case .waiting: .queued
        case .sending: .submitting
        case .accepted: .accepted
        case .checking: .outboxUncertain
        case .retryable: .unconfirmed
        case .delivered: .confirmed
        }
    }

    var queuedDelivery: ChatQueuedDelivery {
        switch self {
        case .waiting: .waiting
        case .sending: .submitting
        case .accepted: .accepted
        case .checking, .retryable: .uncertain
        case .delivered: .accepted
        }
    }
}

extension ChatDeliveryState {
    var userMessageStatus: UserMessageStatus {
        switch self {
        case .queued: .waiting
        case .submitting: .sending
        case .accepted: .accepted
        case .confirmed: .delivered
        case .unconfirmed: .retryable
        case .outboxUncertain: .checking
        }
    }
}

extension UserMessageStatus {
    init(delivery: ChatDeliveryState, failed: Bool = false) {
        if failed, delivery == .outboxUncertain {
            self = .retryable
        } else {
            self = delivery.userMessageStatus
        }
    }
}

enum SessionAttention: Equatable, Sendable {
    case none
    case login
    case approval
    case clarify
    case storage
    case cancelled
    case interrupted

    static func resolve(
        authenticationRequired: Bool,
        approvals: Int,
        clarifies: Int,
        storageDamaged: Bool,
        runCancelled: Bool,
        runInterrupted: Bool
    ) -> Self {
        if authenticationRequired { return .login }
        if approvals > 0 { return .approval }
        if clarifies > 0 { return .clarify }
        if storageDamaged { return .storage }
        if runCancelled { return .cancelled }
        if runInterrupted { return .interrupted }
        return .none
    }
}
