import Foundation

final class NotificationNavigation {
    nonisolated(unsafe) static let shared = NotificationNavigation()

    static let changed = Notification.Name("Hermes.notificationNavigation.changed")

    struct Target: Equatable, Sendable {
        let instanceID: String
        let accountScope: String
        let sessionID: String

        var isScoped: Bool { !instanceID.isEmpty && !accountScope.isEmpty }
    }

    @discardableResult
    func consume(target: Target) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard pending == target else { return false }
        pending = nil
        return true
    }

    @discardableResult
    func consume(sessionID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard pending?.sessionID == sessionID else { return false }
        pending = nil
        return true
    }

    private let lock = NSLock()
    private var pending: Target?

    init() {}

    var pendingTarget: Target? {
        lock.lock(); defer { lock.unlock() }
        return pending
    }

    var pendingSessionID: String? { pendingTarget?.sessionID }

    func open(sessionID: String) {
        open(sessionID: sessionID, instanceID: "", accountScope: "")
    }

    func open(sessionID: String, instanceID: String, accountScope: String) {
        guard !sessionID.isEmpty else { return }
        lock.lock()
        pending = Target(instanceID: instanceID, accountScope: accountScope, sessionID: sessionID)
        lock.unlock()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.changed, object: nil)
        }
    }

    func take() -> String? {
        lock.lock(); defer { lock.unlock() }
        let value = pending?.sessionID
        pending = nil
        return value
    }
}
