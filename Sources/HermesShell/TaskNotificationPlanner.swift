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
        guard settings.approvalEnabled else { return nil }
        guard !appActive || foregroundSessionID != sessionID else { return nil }
        let stableID = scopedIdentifier("approval", instanceID: instanceID,
                                        accountScope: accountScope, sessionID: sessionID, detail: requestID)
        return TaskNotification(kind: .approvalPending,
                                instanceID: instanceID,
                                accountScope: accountScope,
                                sessionID: sessionID,
                                sessionTitle: displayTitle(title),
                                stableID: stableID)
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
        guard settings.clarifyEnabled else { return nil }
        guard !appActive || foregroundSessionID != sessionID else { return nil }
        return TaskNotification(
            kind: .clarifyPending,
            instanceID: instanceID,
            accountScope: accountScope,
            sessionID: sessionID,
            sessionTitle: displayTitle(title),
            stableID: scopedIdentifier("clarify", instanceID: instanceID,
                accountScope: accountScope, sessionID: sessionID, detail: requestID))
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
        guard settings.finishedEnabled else { return nil }
        guard !appActive || foregroundSessionID != sessionID else { return nil }
        let stableID = scopedIdentifier("finished", instanceID: instanceID,
                                        accountScope: accountScope, sessionID: sessionID, detail: runID)
        return TaskNotification(kind: .runFinished,
                                instanceID: instanceID,
                                accountScope: accountScope,
                                sessionID: sessionID,
                                sessionTitle: displayTitle(title),
                                stableID: stableID)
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
        guard settings.recoveryEnabled else { return nil }
        guard !appActive || foregroundSessionID != sessionID else { return nil }
        return TaskNotification(kind: .recoveryIssue,
                                instanceID: instanceID,
                                accountScope: accountScope,
                                sessionID: sessionID,
                                sessionTitle: displayTitle(title),
                                stableID: scopedIdentifier("recovery", instanceID: instanceID,
                                    accountScope: accountScope, sessionID: sessionID, detail: nil))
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
