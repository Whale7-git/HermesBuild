import Foundation

enum ChatMessageDeliveryStatus: Equatable {
    case waiting, sending, accepted, checking, retryable, delivered

    init(delivery: ChatDeliveryState, failed: Bool = false) {
        switch delivery {
        case .queued: self = .waiting
        case .submitting: self = .sending
        case .accepted: self = .accepted
        case .confirmed: self = .delivered
        case .unconfirmed: self = .retryable
        case .outboxUncertain: self = failed ? .retryable : .checking
        }
    }

    var title: String {
        switch self {
        case .waiting: return "待发送"
        case .sending: return "发送中"
        case .accepted: return "已受理"
        case .checking: return "正在确认结果"
        case .retryable: return "未发送，可重试"
        case .delivered: return "已送达"
        }
    }

    var symbol: String {
        switch self {
        case .waiting: return "clock"
        case .sending: return "arrow.up.circle"
        case .accepted: return "checkmark"
        case .checking: return "questionmark.circle"
        case .retryable: return "exclamationmark.circle.fill"
        case .delivered: return "checkmark.circle.fill"
        }
    }

    var showsDetails: Bool {
        switch self {
        case .waiting, .checking, .retryable: return true
        case .sending, .accepted, .delivered: return false
        }
    }

    var accessibilityHint: String? {
        switch self {
        case .waiting: return "打开消息队列"
        case .checking, .retryable: return "打开发送详情"
        case .sending, .accepted, .delivered: return nil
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
