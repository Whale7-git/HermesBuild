import Foundation

enum TaskNotificationPlanner {

    struct Settings: Equatable, Sendable {
        var approvalEnabled: Bool
        var clarifyEnabled: Bool
        var finishedEnabled: Bool
        var recoveryEnabled: Bool

        init(approvalEnabled: Bool = true,
             clarifyEnabled: Bool? = nil,
             finishedEnabled: Bool = true,
             recoveryEnabled: Bool = true) {
            self.approvalEnabled = approvalEnabled
            self.clarifyEnabled = clarifyEnabled ?? approvalEnabled
            self.finishedEnabled = finishedEnabled
            self.recoveryEnabled = recoveryEnabled
        }
    }

    static let untitledSession = "未命名会话"

    static func approval(
        requestID: String?,
        sessionID: String,
        title: String,
        settings: Settings,
        foregroundSessionID: String?,
        appActive: Bool = true,
        instanceID: String = "",
        accountScope: String = ""
    ) -> TaskNotification? {
        make(kind: .approvalPending, detail: requestID, sessionID: sessionID, title: title,
             enabled: settings.approvalEnabled, foregroundSessionID: foregroundSessionID,
             appActive: appActive, instanceID: instanceID, accountScope: accountScope)
    }

    static func clarify(
        requestID: String?,
        sessionID: String,
        title: String,
        settings: Settings,
        foregroundSessionID: String?,
        appActive: Bool = true,
        instanceID: String = "",
        accountScope: String = ""
    ) -> TaskNotification? {
        make(kind: .clarifyPending, detail: requestID, sessionID: sessionID, title: title,
             enabled: settings.clarifyEnabled, foregroundSessionID: foregroundSessionID,
             appActive: appActive, instanceID: instanceID, accountScope: accountScope)
    }

    static func finished(
        runID: String?,
        sessionID: String,
        title: String,
        settings: Settings,
        foregroundSessionID: String?,
        appActive: Bool = true,
        instanceID: String = "",
        accountScope: String = ""
    ) -> TaskNotification? {
        make(kind: .runFinished, detail: runID, sessionID: sessionID, title: title,
             enabled: settings.finishedEnabled, foregroundSessionID: foregroundSessionID,
             appActive: appActive, instanceID: instanceID, accountScope: accountScope)
    }

    static func recovery(
        sessionID: String,
        title: String,
        settings: Settings,
        foregroundSessionID: String?,
        appActive: Bool = true,
        instanceID: String = "",
        accountScope: String = ""
    ) -> TaskNotification? {
        make(kind: .recoveryIssue, detail: nil, sessionID: sessionID, title: title,
             enabled: settings.recoveryEnabled, foregroundSessionID: foregroundSessionID,
             appActive: appActive, instanceID: instanceID, accountScope: accountScope)
    }

    private static func make(
        kind: TaskNotification.Kind,
        detail: String?,
        sessionID: String,
        title: String,
        enabled: Bool,
        foregroundSessionID: String?,
        appActive: Bool,
        instanceID: String,
        accountScope: String
    ) -> TaskNotification? {
        guard enabled else { return nil }
        guard !appActive || foregroundSessionID != sessionID else { return nil }
        return TaskNotification(
            kind: kind,
            instanceID: instanceID,
            accountScope: accountScope,
            sessionID: sessionID,
            sessionTitle: displayTitle(title),
            stableID: scopedIdentifier(kind.identifier, instanceID: instanceID,
                accountScope: accountScope, sessionID: sessionID, detail: detail))
    }

    private static func identifier(_ kind: String, sessionID: String, detail: String?) -> String {
        guard let detail, !detail.isEmpty else { return kind + "." + sessionID }
        return kind + "." + sessionID + "." + detail
    }

    private static func scopedIdentifier(_ kind: String, instanceID: String,
                                         accountScope: String, sessionID: String,
                                         detail: String?) -> String {
        guard !instanceID.isEmpty, !accountScope.isEmpty else {
            return identifier(kind, sessionID: sessionID, detail: detail)
        }
        let values = [kind, instanceID, accountScope, sessionID, detail ?? ""]
        if let data = try? JSONEncoder().encode(values) {
            return "scoped." + data.base64EncodedString()
        }
        return "scoped-len." + values.map { "\($0.utf8.count):\($0)" }.joined()
    }

    static func requestIdentifier(kind: String, requestID: String?,
                                  sessionID: String, instanceID: String,
                                  accountScope: String) -> String {
        scopedIdentifier(kind, instanceID: instanceID, accountScope: accountScope,
                         sessionID: sessionID, detail: requestID)
    }

    private static func displayTitle(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? untitledSession : trimmed
    }
}
