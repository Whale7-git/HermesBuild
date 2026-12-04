import Foundation

struct TaskAcknowledgement: Codable, Equatable, Sendable {
    let sessionID: String
    let signal: SessionTaskSignal
    let observedAt: Double
    let acknowledgedAt: Double

    static let retention: TimeInterval = 90 * 86_400

    static func isAcknowledgeable(_ signal: SessionTaskSignal) -> Bool {
        signal == .recoveryIssue
    }

    func covers(sessionID otherID: String, observation: SessionTaskObservation) -> Bool {
        guard otherID == sessionID else { return false }
        guard observation.signals.contains(signal) else { return false }
        return observation.version(for: signal) == observedAt
    }
}

// MARK: - 展示侧过滤

extension TaskAcknowledgement {

    static func visibleSessionIDs(
        observations: [String: SessionTaskObservation],
        acknowledgements: [TaskAcknowledgement]
    ) -> Set<String> {
        var visible = Set<String>()
        for (sessionID, observation) in observations {
            let covered = acknowledgements.contains {
                $0.covers(sessionID: sessionID, observation: observation)
            }
            if !covered { visible.insert(sessionID) }
        }
        return visible
    }

    static func removing(
        _ acknowledgement: TaskAcknowledgement,
        from all: [TaskAcknowledgement]
    ) -> [TaskAcknowledgement] {
        all.filter { $0 != acknowledgement }
    }

    static func pruning(_ all: [TaskAcknowledgement], now: TimeInterval) -> [TaskAcknowledgement] {
        all.filter { now - $0.acknowledgedAt <= retention }
    }

}
