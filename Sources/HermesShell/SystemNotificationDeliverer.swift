import Foundation

#if canImport(UserNotifications)
import UserNotifications
#endif

enum TaskNotificationAuthorization: String, Equatable, Sendable {
    case notDetermined
    case denied
    case authorized
    case provisional
}

protocol TaskNotificationDelivering: AnyObject {
    func deliver(_ notification: TaskNotification, sound: Bool) async
    func authorizationStatus() async -> TaskNotificationAuthorization
    func requestAuthorization() async -> TaskNotificationAuthorization
    func remove(identifier: String) async
}

extension TaskNotificationDelivering {
    func remove(identifier: String) async {}
}

#if canImport(UserNotifications)

final class SystemNotificationDeliverer: NSObject, TaskNotificationDelivering,
                                         UNUserNotificationCenterDelegate {

    static let shared = SystemNotificationDeliverer()

    func install() {
        UNUserNotificationCenter.current().delegate = self
    }

    func deliver(_ notification: TaskNotification, sound: Bool) async {
        var status = await authorizationStatus()
        if status == .notDetermined {
            status = await requestAuthorization()
        }
        guard status == .authorized || status == .provisional else {
            await RuntimeLogRecorder.shared.record(.warning, "notify",
                "skip delivery kind=\(notification.kind) status=\(status.rawValue)")
            return
        }

        let content = UNMutableNotificationContent()
        content.title = Self.title(for: notification.kind)
        content.body = Self.body(for: notification)
        if sound { content.sound = .default }
        content.userInfo = [
            Self.sessionIDKey: notification.sessionID,
            Self.instanceIDKey: notification.instanceID,
            Self.accountScopeKey: notification.accountScope
        ]

        let request = UNNotificationRequest(identifier: notification.stableID,
                                            content: content,
                                            trigger: nil)
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            await RuntimeLogRecorder.shared.record(
                .error, "notify",
                "delivery failed kind=\(notification.kind) err=\(error.localizedDescription)")
        }
    }

    func remove(identifier: String) async {
        guard !identifier.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
    }

    static let sessionIDKey = "sessionID"
    static let instanceIDKey = "instanceID"
    static let accountScopeKey = "accountScope"

    func authorizationStatus() async -> TaskNotificationAuthorization {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .authorized: return .authorized
        case .provisional, .ephemeral: return .provisional
        @unknown default: return .notDetermined
        }
    }

    func requestAuthorization() async -> TaskNotificationAuthorization {
        do {
            _ = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .badge, .sound])
        } catch {
            await RuntimeLogRecorder.shared.record(.error, "notify",
                "authorization request failed err=\(error.localizedDescription)")
        }
        return await authorizationStatus()
    }

    // MARK: - 前台策略

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        []
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async -> Void {
        let info = response.notification.request.content.userInfo
        guard let sessionID = info[Self.sessionIDKey] as? String, !sessionID.isEmpty,
              let instanceID = info[Self.instanceIDKey] as? String, !instanceID.isEmpty,
              let accountScope = info[Self.accountScopeKey] as? String, !accountScope.isEmpty else { return }
        NotificationNavigation.shared.open(sessionID: sessionID,
            instanceID: instanceID, accountScope: accountScope)
    }

    // MARK: - 文案

    private static func title(for kind: TaskNotification.Kind) -> String {
        switch kind {
        case .approvalPending: return "需要你确认"
        case .clarifyPending: return "需要你补充信息"
        case .runFinished: return "处理完成"
        case .recoveryIssue: return "后台恢复需处理"
        }
    }

    private static func body(for notification: TaskNotification) -> String {
        switch notification.kind {
        case .approvalPending:
            return notification.sessionTitle + "：回复停在审批步骤"
        case .clarifyPending:
            return notification.sessionTitle + "：回复在等你补充信息"
        case .runFinished:
            return notification.sessionTitle + "：本轮已结束"
        case .recoveryIssue:
            return notification.sessionTitle + "：检查恢复记录后继续"
        }
    }
}

#else

final class SystemNotificationDeliverer: TaskNotificationDelivering {
    static let shared = SystemNotificationDeliverer()
    private(set) var delivered: [TaskNotification] = []
    private(set) var removedIdentifiers: [String] = []

    func install() {}

    func deliver(_ notification: TaskNotification, sound: Bool) async {
        delivered.append(notification)
    }

    func authorizationStatus() async -> TaskNotificationAuthorization { .authorized }

    func requestAuthorization() async -> TaskNotificationAuthorization { .authorized }

    func remove(identifier: String) async { removedIdentifiers.append(identifier) }
}

#endif
