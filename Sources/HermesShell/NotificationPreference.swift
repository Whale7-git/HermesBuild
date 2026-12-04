import Foundation

enum NotificationPreference {
    enum Key: String, CaseIterable {
        case approval = "hermesNotifyApproval", finished = "hermesNotifyFinished"
        case recovery = "hermesNotifyRecovery", sound = "hermesNotifySound"
    }

    private static func flag(_ key: Key, fallback: Bool) -> Bool {
        let name = key.rawValue
        guard UserDefaults.standard.object(forKey: name) != nil else { return fallback }
        return UserDefaults.standard.bool(forKey: name)
    }

    static var approval: Bool { flag(.approval, fallback: true) }
    static var finished: Bool { flag(.finished, fallback: true) }
    static var recovery: Bool { flag(.recovery, fallback: true) }
    static var sound: Bool { flag(.sound, fallback: false) }
    static var settings: TaskNotificationPlanner.Settings {
        TaskNotificationPlanner.Settings(approvalEnabled: approval, clarifyEnabled: approval, finishedEnabled: finished, recoveryEnabled: recovery)
    }
}
