import Foundation

typealias ChatMessageDeliveryStatus = UserMessageStatus

extension UserMessageStatus {
    var symbol: String {
        switch self {
        case .waiting: "clock"
        case .sending: "arrow.up.circle"
        case .accepted: "checkmark"
        case .checking: "questionmark.circle"
        case .retryable: "exclamationmark.circle.fill"
        case .delivered: "checkmark.circle.fill"
        }
    }

    var showsDetails: Bool {
        switch self {
        case .waiting, .checking, .retryable: true
        case .sending, .accepted, .delivered: false
        }
    }

    var accessibilityHint: String? {
        switch self {
        case .waiting: "打开消息队列"
        case .checking, .retryable: "打开发送详情"
        case .sending, .accepted, .delivered: nil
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
