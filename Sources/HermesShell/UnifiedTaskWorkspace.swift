import Foundation

struct UnifiedTaskEntry: Identifiable {
    enum Group: Int, CaseIterable {
        case attention
        case running
        case verification

        var title: String {
            switch self {
            case .attention: return "需要处理"
            case .running: return "最近确认运行"
            case .verification: return "状态未确认"
            }
        }
    }

    let record: UnifiedSessionRecord
    let group: Group
    let status: String
    let evidence: String
    var id: String { record.id }
}

struct UnifiedTaskSourceState {
    let observations: [String: SessionTaskObservation]
    let lastSuccessfulList: Date?
    let failed: Bool
}

enum UnifiedRunEvidence: Equatable {
    case recentlyRunning
    case historicalRunning
    case recentlyNotRunning
    case unknown

    static func fresh(lastSuccessfulList: Date?, failed: Bool, now: Date) -> Bool {
        guard !failed, let lastSuccessfulList else { return false }
        let age = now.timeIntervalSince(lastSuccessfulList)
        return age >= 0 && age <= UnifiedTaskWorkspace.freshnessWindow
    }

    static func evaluate(isStreaming: Bool?, lastSuccessfulList: Date?,
                         failed: Bool, now: Date) -> UnifiedRunEvidence {
        let recent = fresh(lastSuccessfulList: lastSuccessfulList, failed: failed, now: now)
        switch isStreaming {
        case true: return recent ? .recentlyRunning : .historicalRunning
        case false: return recent ? .recentlyNotRunning : .unknown
        case nil: return .unknown
        }
    }
}

enum UnifiedTaskWorkspace {
    static let freshnessWindow: TimeInterval = 120

    static func nextEvidenceExpiry(lastSuccess: [Date], after now: Date) -> Date? {
        lastSuccess.map { $0.addingTimeInterval(freshnessWindow + 0.02) }
            .filter { $0 > now }
            .min()
    }

    static func entries(records: [UnifiedSessionRecord],
                        states: [UnifiedSessionIdentity: UnifiedTaskSourceState],
                        now: Date = Date()) -> [UnifiedTaskEntry] {
        records.compactMap { record in
            guard let source = states[record.identity] else { return nil }
            let runEvidence = UnifiedRunEvidence.evaluate(
                isStreaming: record.session.isStreaming,
                lastSuccessfulList: source.lastSuccessfulList,
                failed: source.failed, now: now)
            let recentlyConfirmed = UnifiedRunEvidence.fresh(
                lastSuccessfulList: source.lastSuccessfulList,
                failed: source.failed, now: now)
            let observation = source.observations[record.session.sessionId]
            let localSignals = observation?.signals ?? []
            let reportedRunning = runEvidence == .recentlyRunning
                || runEvidence == .historicalRunning
            let verifiedRunning = runEvidence == .recentlyRunning
            let observed = SessionTaskCenter.summary(
                sessionID: record.session.sessionId,
                serverStreaming: recentlyConfirmed ? record.session.isStreaming : nil,
                observation: observation)
            guard observed != nil || reportedRunning else { return nil }

            let evidence: String
            if source.failed { evidence = "实例刷新失败 · 历史记录，状态未确认" }
            else if !recentlyConfirmed { evidence = "列表未近期确认 · 历史记录" }
            else { evidence = "最近 2 分钟内确认过会话列表 · 非实时监测" }

            if let observed, observed.needsAttention {
                if recentlyConfirmed {
                    return UnifiedTaskEntry(
                        record: record, group: .attention,
                        status: "本机记录：\(observed.title)。打开会话查看详情",
                        evidence: evidence)
                }
                return UnifiedTaskEntry(
                    record: record, group: .verification,
                    status: "上次记录：\(observed.title)。打开会话同步",
                    evidence: evidence)
            }
            if localSignals.contains(.stopping) {
                return UnifiedTaskEntry(
                    record: record, group: .verification,
                    status: "尚未确认是否已停止。打开会话同步",
                    evidence: evidence)
            }
            if verifiedRunning {
                return UnifiedTaskEntry(
                    record: record, group: .running,
                    status: "服务端最近报告运行中",
                    evidence: evidence)
            }
            if reportedRunning {
                return UnifiedTaskEntry(
                    record: record, group: .verification,
                    status: "历史记录显示运行，当前状态待刷新",
                    evidence: evidence)
            }
            return nil
        }
        .sorted {
            if $0.group != $1.group { return $0.group.rawValue < $1.group.rawValue }
            let left = $0.record.session.updatedDate?.timeIntervalSince1970 ?? 0
            let right = $1.record.session.updatedDate?.timeIntervalSince1970 ?? 0
            return left != right ? left > right : $0.id < $1.id
        }
    }
}
