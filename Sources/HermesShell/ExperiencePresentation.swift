import Foundation

enum ChatMessageDeliveryStatus: Equatable {
    case queued, sending, sent, delivered, failed, unknown

    init(delivery: ChatDeliveryState, failed: Bool = false) {
        switch delivery {
        case .queued: self = .queued
        case .submitting: self = .sending
        case .accepted: self = .sent
        case .confirmed: self = .delivered
        case .unconfirmed, .outboxUncertain: self = failed ? .failed : .unknown
        }
    }

    var title: String {
        switch self {
        case .queued: return "待发送"
        case .sending: return "发送中"
        case .sent: return "已发送"
        case .delivered: return "已送达"
        case .failed: return "发送失败"
        case .unknown: return "未确认"
        }
    }

    var symbol: String {
        switch self {
        case .queued: return "clock"
        case .sending: return "arrow.up.circle"
        case .sent: return "checkmark"
        case .delivered: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        case .unknown: return "questionmark.circle"
        }
    }

    var showsDetails: Bool {
        switch self {
        case .queued, .failed, .unknown: return true
        case .sending, .sent, .delivered: return false
        }
    }

    var accessibilityHint: String? {
        switch self {
        case .queued: return "打开消息队列"
        case .failed, .unknown: return "打开发送详情"
        case .sending, .sent, .delivered: return nil
        }
    }
}

enum SessionRecencyBucket: Int, CaseIterable, Identifiable {
    case today, yesterday, week, earlier, unknown
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .today: return "今天"
        case .yesterday: return "昨天"
        case .week: return "最近 7 天"
        case .earlier: return "更早"
        case .unknown: return "其他会话"
        }
    }
    static func bucket(for date: Date?, now: Date = Date(), calendar: Calendar = .current) -> Self {
        guard let date, date.timeIntervalSince1970.isFinite else { return .unknown }
        if calendar.isDate(date, inSameDayAs: now) { return .today }
        let start = calendar.startOfDay(for: now)
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: start),
           calendar.isDate(date, inSameDayAs: yesterday) { return .yesterday }
        if let week = calendar.date(byAdding: .day, value: -6, to: start), date >= week, date < start {
            return .week
        }
        return .earlier
    }
}

struct ChatTaskSummary: Equatable {
    enum Kind { case idle, progress, queued, attention }
    let kind: Kind
    let title: String
    let detail: String?
    var visible: Bool { kind != .idle }
    var needsActionBar: Bool { kind == .queued || kind == .attention }
    init(activity: String, progressing: Bool, queued: Int, submitting: Int,
         uncertain: Int, accepted: Int = 0, needsVerification: Bool, hasError: Bool, storageIssue: Bool) {
        let waiting = max(0, queued)
        if storageIssue {
            kind = .attention; title = "本地数据需要检查"; detail = "查看恢复与保存状态"
        } else if uncertain > 0 {
            kind = .attention; title = "发送结果未确认"
            detail = "\(uncertain) 条结果未确认 · 不会自动重发"
        } else if needsVerification {
            kind = .attention; title = "回复状态未确认"; detail = "查看详情"
        } else if hasError {
            kind = .attention; title = "操作未完成"; detail = "查看详情与恢复操作"
        } else if accepted > 0 {
            kind = .queued
            title = waiting > 0 ? "待发送 \(waiting) 条" : "已提交 \(accepted) 条，等待回复"
            detail = waiting > 0 ? "另有 \(accepted) 条已提交，等待回复" : "查看消息队列"
        } else if waiting > 0 {
            kind = .queued
            title = "待发送 \(waiting) 条"
            detail = progressing ? "\(activity) · 查看消息队列" : "查看消息队列"
        } else if progressing || submitting > 0 {
            kind = .progress; title = activity
            detail = nil
        } else {
            kind = .idle; title = "就绪"; detail = nil
        }
    }
}
