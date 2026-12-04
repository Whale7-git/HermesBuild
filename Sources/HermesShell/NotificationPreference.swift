import Foundation

enum NotificationPreference {
    static let approvalKey = "hermesNotifyApproval"
    static let finishedKey = "hermesNotifyFinished"
    static let recoveryKey = "hermesNotifyRecovery"
    static let soundKey = "hermesNotifySound"

    private static func flag(_ key: String, default fallback: Bool) -> Bool {
        guard UserDefaults.standard.object(forKey: key) != nil else { return fallback }
        return UserDefaults.standard.bool(forKey: key)
    }

    static var approval: Bool { flag(approvalKey, default: true) }
    static var finished: Bool { flag(finishedKey, default: true) }
    static var recovery: Bool { flag(recoveryKey, default: true) }
    static var sound: Bool { flag(soundKey, default: false) }

    static var clarify: Bool { approval }
}
