import Foundation

struct StorageCleanupReport: Sendable {
    let localFailure: LocalStoreWriteFailure?
    let history: ChatHistoryStore.CleanupReport
    let defaultsSucceeded: Bool

    var succeeded: Bool {
        localFailure == nil && history.succeeded && defaultsSucceeded
    }
}

@MainActor
enum StorageLifecycle {
    static func removeScope(
        _ scope: StorageScope,
        defaults: UserDefaults = .standard,
        sessionRefreshClock: SessionRefreshClock,
        rootDirectory: URL = LocalDataFileStore.defaultRoot,
        historyRootDirectory: URL? = nil
    ) async -> StorageCleanupReport {
        GatewayRunStore.removeAll(instanceID: scope.instanceID,
                                  accountScope: scope.accountScope, defaults: defaults)
        ImageRatioStore.shared.remove(scope: scope.displayScope)
        ChatAttachmentPlaceholderStore.shared.removeScope(scope.displayScope)
        RecentModelStore.shared.remove(scope: scope.displayScope)
        sessionRefreshClock.remove(scope: scope.displayScope)
        let draft = ChatDraftStore.removeAll(
            instanceID: scope.instanceID, accountScope: scope.accountScope,
            defaults: defaults, fileRootDirectory: rootDirectory)
        ChatReadingPositionStore.removeAll(
            instanceID: scope.instanceID, accountScope: scope.accountScope, defaults: defaults)
        ChatReaderPositionStore.removeAll(
            instanceID: scope.instanceID, accountScope: scope.accountScope, defaults: defaults)
        ChatCellStateStore.removeAll(
            instanceID: scope.instanceID, accountScope: scope.accountScope, defaults: defaults)
        SessionTaskStore.remove(instanceID: scope.instanceID,
                                accountScope: scope.accountScope, defaults: defaults)
        CreatedSessionRecoveryStore.remove(
            instanceID: scope.instanceID, accountScope: scope.accountScope, defaults: defaults)
        let completionKey = ScopedKey.completedSessions(scope: scope)
        let acknowledgementKey = ScopedKey.taskAcknowledgements(scope: scope)
        defaults.removeObject(forKey: completionKey)
        defaults.removeObject(forKey: acknowledgementKey)
        let history = await ChatHistoryStore.remove(
            instanceID: scope.instanceID, accountScope: scope.accountScope,
            rootDirectory: historyRootDirectory)
        return StorageCleanupReport(
            localFailure: draft.failure,
            history: history,
            defaultsSucceeded: defaults.stringArray(forKey: completionKey) == nil
                && defaults.data(forKey: acknowledgementKey) == nil)
    }

    static func removeSession(
        _ scope: StorageScope,
        defaults: UserDefaults = .standard,
        rootDirectory: URL = LocalDataFileStore.defaultRoot,
        historyRootDirectory: URL? = nil
    ) async -> StorageCleanupReport {
        guard let sessionID = scope.sessionID else {
            return StorageCleanupReport(
                localFailure: .encoding, history: .empty, defaultsSucceeded: true)
        }
        let draft = ChatDraftStore.removeSession(
            instanceID: scope.instanceID, accountScope: scope.accountScope,
            sessionID: sessionID, defaults: defaults, fileRootDirectory: rootDirectory)
        ChatReadingPositionStore(instanceID: scope.instanceID,
            accountScope: scope.accountScope, sessionID: sessionID,
            defaults: defaults).remove()
        ChatReaderPositionStore(instanceID: scope.instanceID,
            accountScope: scope.accountScope, sessionID: sessionID,
            defaults: defaults).remove()
        ChatCellStateStore(instanceID: scope.instanceID,
            accountScope: scope.accountScope, sessionID: sessionID,
            defaults: defaults).remove()
        let historyStore = ChatHistoryStore(
            instanceID: scope.instanceID, sessionID: sessionID,
            accountScope: scope.accountScope)
        let history = await historyStore.remove()
        return StorageCleanupReport(
            localFailure: draft.failure, history: history, defaultsSucceeded: true)
    }
}
