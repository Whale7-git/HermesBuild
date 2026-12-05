import Foundation

enum SessionTaskSignal: String, Codable, CaseIterable, Sendable {
    case running
    case waitingForApproval
    case waitingForClarify
    case stopping
    case needsVerification
    case recoveryIssue
    case recoveryTracked
    case synchronizing
    case terminalFailed
    case terminalCancelled
    case terminalInterrupted
}

struct SessionTaskObservation: Codable, Equatable, Sendable {
    var signals: Set<SessionTaskSignal>
    var observedAt: Double
    var signalVersions: [String: Double]? = nil

    init(signals: Set<SessionTaskSignal>, observedAt: Date = Date(),
         signalVersions: [String: Double]? = nil) {
        self.signals = signals
        self.observedAt = observedAt.timeIntervalSince1970
        self.signalVersions = signalVersions ?? Dictionary(
            uniqueKeysWithValues: signals.map { ($0.rawValue, observedAt.timeIntervalSince1970) })
    }

    func version(for signal: SessionTaskSignal) -> Double {
        signalVersions?[signal.rawValue] ?? observedAt
    }

    static func updating(_ previous: SessionTaskObservation?,
                         signals: Set<SessionTaskSignal>,
                         at date: Date = Date()) -> SessionTaskObservation {
        var versions: [String: Double] = [:]
        for signal in signals {
            if let previous, previous.signals.contains(signal) {
                versions[signal.rawValue] = previous.version(for: signal)
            } else {
                versions[signal.rawValue] = date.timeIntervalSince1970
            }
        }
        return SessionTaskObservation(signals: signals, observedAt: date,
                                      signalVersions: versions)
    }
}

enum SessionRequestSignalLedger {
    struct Key: Hashable {
        let signal: SessionTaskSignal
        let sessionID: String
        let requestID: String?
    }

    static func arrived(_ signal: SessionTaskSignal, sessionID: String,
                        requestID: String?, index: inout Set<Key>,
                        current: Set<SessionTaskSignal>) -> Set<SessionTaskSignal> {
        index.insert(Key(signal: signal, sessionID: sessionID,
                         requestID: normalized(requestID)))
        var updated = current
        updated.insert(signal)
        return updated
    }

    static func resolved(_ signal: SessionTaskSignal, sessionID: String,
                         requestID: String?, index: inout Set<Key>,
                         current: Set<SessionTaskSignal>) -> Set<SessionTaskSignal> {
        let id = normalized(requestID)
        let removed = index.remove(Key(signal: signal, sessionID: sessionID,
                                       requestID: id)) != nil
        var updated = current
        let stillObserved = index.contains {
            $0.sessionID == sessionID && $0.signal == signal
        }
        if id == nil {
            if removed || updated.contains(signal) {
                updated.insert(.needsVerification)
            }
            if !stillObserved { updated.remove(signal) }
        } else if removed {
            if !stillObserved { updated.remove(signal) }
        } else if updated.contains(signal) {
            updated.insert(.needsVerification)
        }
        return updated
    }

    private static func normalized(_ id: String?) -> String? {
        guard let id, !id.isEmpty else { return nil }
        return id
    }
}

struct SessionTaskSummary: Identifiable, Equatable, Sendable {
    let sessionID: String
    let signals: Set<SessionTaskSignal>

    var id: String { sessionID }
    var needsAttention: Bool {
        signals.contains(.waitingForApproval) || signals.contains(.waitingForClarify)
            || signals.contains(.needsVerification)
            || signals.contains(.recoveryIssue)
            || signals.contains(.terminalFailed) || signals.contains(.terminalInterrupted)
    }
    var isRunning: Bool {
        signals.contains(.running) || signals.contains(.stopping) || signals.contains(.synchronizing)
    }

    var title: String {
        if signals.contains(.waitingForApproval) { return "等待你确认" }
        if signals.contains(.waitingForClarify) { return "等待你补充信息" }
        if signals.contains(.recoveryIssue) { return "本地数据需处理" }
        if signals.contains(.needsVerification) { return "发送记录需检查" }
        if signals.contains(.stopping) { return "正在停止" }
        if signals.contains(.terminalFailed) { return "任务失败" }
        if signals.contains(.terminalInterrupted) { return "任务中断" }
        if signals.contains(.terminalCancelled) { return "任务已取消" }
        if signals.contains(.synchronizing) { return "正在同步" }
        return "正在处理"
    }

    var detail: String {
        if signals.contains(.waitingForApproval) { return "回复停在审批步骤" }
        if signals.contains(.waitingForClarify) { return "Hermes 正在等待你的回答" }
        if signals.contains(.recoveryIssue) { return "打开会话检查本地记录" }
        if signals.contains(.needsVerification) { return "本地记录暂时无法读取；不会自动重发" }
        if signals.contains(.stopping) { return "等待服务端确认" }
        if signals.contains(.terminalFailed) || signals.contains(.terminalInterrupted) || signals.contains(.terminalCancelled) { return "已同步最新历史，打开会话查看" }
        if signals.contains(.synchronizing) { return "自动同步任务结果" }
        return "后台仍在运行"
    }

    var icon: String {
        if signals.contains(.waitingForApproval) { return "hand.raised.fill" }
        if signals.contains(.waitingForClarify) { return "text.bubble.fill" }
        if signals.contains(.recoveryIssue) { return "exclamationmark.triangle.fill" }
        if signals.contains(.needsVerification) { return "clock.badge.questionmark" }
        if signals.contains(.stopping) { return "stop.circle.fill" }
        if signals.contains(.terminalFailed) || signals.contains(.terminalInterrupted) { return "exclamationmark.circle" }
        if signals.contains(.terminalCancelled) { return "stop.circle" }
        return "waveform"
    }
}

enum SessionTaskCenter {
    static func summary(
        sessionID: String,
        serverStreaming: Bool?,
        observation: SessionTaskObservation?
    ) -> SessionTaskSummary? {
        var signals = observation?.signals ?? []
        signals.remove(.recoveryTracked)
        if serverStreaming == true {
            signals.insert(.running)
        } else if serverStreaming == false {
            signals.remove(.running)
        }
        return signals.isEmpty ? nil : SessionTaskSummary(sessionID: sessionID, signals: signals)
    }

    static func summaries(
        sessions: [SessionSummary],
        observations: [String: SessionTaskObservation]
    ) -> [SessionTaskSummary] {
        var updatedAt: [String: Double] = [:]
        for session in sessions {
            updatedAt[session.sessionId] = max(updatedAt[session.sessionId] ?? 0,
                                               session.updatedDate?.timeIntervalSince1970 ?? 0)
        }
        return sessions.compactMap { session in
            summary(sessionID: session.sessionId, serverStreaming: session.isStreaming,
                    observation: observations[session.sessionId])
        }
        .sorted { lhs, rhs in
            if lhs.needsAttention != rhs.needsAttention { return lhs.needsAttention }
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
            let left = max(observations[lhs.sessionID]?.observedAt ?? 0,
                           updatedAt[lhs.sessionID] ?? 0)
            let right = max(observations[rhs.sessionID]?.observedAt ?? 0,
                            updatedAt[rhs.sessionID] ?? 0)
            if left != right { return left > right }
            return lhs.sessionID < rhs.sessionID
        }
    }

    static func prune(
        observations: [String: SessionTaskObservation],
        liveSessionIDs: Set<String>
    ) -> [String: SessionTaskObservation] {
        observations.filter {
            !$0.value.signals.isEmpty &&
            (liveSessionIDs.contains($0.key) || $0.value.signals.contains(.recoveryTracked))
        }
    }

    static func persistable(_ signals: Set<SessionTaskSignal>) -> Set<SessionTaskSignal> {
        signals.subtracting([.running])
    }

    static func filteringAcknowledged(
        _ summaries: [SessionTaskSummary],
        observations: [String: SessionTaskObservation],
        acknowledgements: [TaskAcknowledgement]
    ) -> [SessionTaskSummary] {
        guard !acknowledgements.isEmpty else { return summaries }
        return summaries.compactMap { summary -> SessionTaskSummary? in
            guard let observation = observations[summary.sessionID] else { return summary }
            let acknowledged = summary.signals.filter { signal in
                acknowledgements.contains {
                    $0.covers(sessionID: summary.sessionID, observation: observation)
                        && $0.signal == signal
                }
            }
            guard !acknowledged.isEmpty else { return summary }
            let remaining = summary.signals.subtracting(acknowledged)
            guard !remaining.isEmpty else { return nil }
            return SessionTaskSummary(sessionID: summary.sessionID, signals: remaining)
        }
    }
}
