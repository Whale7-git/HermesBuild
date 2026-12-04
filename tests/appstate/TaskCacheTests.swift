import Foundation

extension AppStateTests {
    @MainActor static func assertTaskSnapshots(_ model: AppState, _ label: String) {
        let expected = SessionTaskCenter.summaries(sessions: model.sessions,
                                                  observations: model.sessionTaskObservations)
        precondition(model.sessionTaskSummaries == expected, "\(label): cached summaries")
        for row in model.sessions {
            precondition(model.taskSummary(for: row.id) == expected.first { $0.sessionID == row.id },
                         "\(label): dictionary matches original first lookup")
        }
        for pinned in [false, true] {
            let rows = model.sessions.filter { !pinned || $0.pinned == true }
            let direct = SessionHomeSections(sessions: rows, taskSummaries: expected)
            let cached = model.homeSections(pinnedOnly: pinned)
            precondition(cached.attention == direct.attention && cached.running == direct.running
                         && cached.pinned == direct.pinned && cached.recent == direct.recent,
                         "\(label): all four sections must match filter \(pinned)")
        }
        print("TASK_CACHE_PATH_PASS \(label)")
    }

    @MainActor static func sessionRecoveryEvidenceTests() throws {
        // Three scopes, twelve unresolved sessions: unattempted work wins
        // even when the first batch has already passed its cooldown.
        let keys = (0..<12).map { index in
            DormantRuntimeAdmission.Key(instanceID: "host-\(index % 3)",
                accountScope: "account", sessionID: "session-\(index)")
        }
        let tracked = SessionTaskObservation(signals: [.recoveryTracked])
        precondition(DormantRuntimeAdmission.recoverySignal(for: tracked) == .recoveryTracked)
        precondition(SessionTaskCenter.summary(sessionID: "tracked", serverStreaming: false,
            observation: tracked) == nil, "internal recovery index is not a user-facing warning")
        precondition(SessionTaskCenter.persistable(tracked.signals) == [.recoveryTracked])
        let failed = SessionTaskObservation(signals: [.terminalFailed])
        precondition(DormantRuntimeAdmission.recoverySignal(for: failed) == nil)
        let failedSummary = SessionTaskCenter.summary(sessionID: "failed", serverStreaming: false, observation: failed)
        precondition(failedSummary?.needsAttention == true && failedSummary?.title == "任务失败")
        let cancelled = SessionTaskObservation(signals: [.terminalCancelled])
        precondition(DormantRuntimeAdmission.recoverySignal(for: cancelled) == nil)
        precondition(SessionTaskCenter.summary(sessionID: "cancelled", serverStreaming: false,
            observation: cancelled)?.title == "任务已取消")
        let occupied = [(instance: "one", session: "a"), (instance: "one", session: "b")]
        precondition(!RecoveryScheduler.mayAdmit(instance: "one", session: "c", active: occupied,
            globalLimit: 4, instanceLimit: 2))
        precondition(RecoveryScheduler.mayAdmit(instance: "two", session: "a", active: occupied,
            globalLimit: 4, instanceLimit: 2))
        precondition(!RecoveryScheduler.mayAdmit(instance: "one", session: "a", active: occupied,
            globalLimit: 4, instanceLimit: 3))
        let first = DormantRuntimeAdmission.eligibleKeys(keys, attempted: [:], now: 100)
        precondition(first.count == 5)
        let attempted = Dictionary(uniqueKeysWithValues: first.map { ($0, 100.0) })
        let second = DormantRuntimeAdmission.eligibleKeys(keys, attempted: attempted, now: 161)
        precondition(second.count == 5 && Set(first).isDisjoint(with: Set(second)))
        let secondAttempts = attempted.merging(
            Dictionary(uniqueKeysWithValues: second.map { ($0, 161.0) })) { _, new in new }
        let third = DormantRuntimeAdmission.eligibleKeys(keys, attempted: secondAttempts, now: 222)
        precondition(Set(first + second + third) == Set(keys))
        precondition(DormantRuntimeAdmission.eligibleKeys(first, attempted: attempted,
            now: 101).isEmpty)
        var coordinator = DormantRuntimeAdmission()
        let backend = HermesAPI(baseURL: "https://recovery-admission.test")
        let candidates = keys.map { DormantRuntimeAdmission.Candidate(
            key: $0, observation: tracked, api: backend) }
        var rejected: [DormantRuntimeAdmission.Key] = []
        coordinator.schedule(candidates: candidates, limit: 1, now: 100,
            isEligible: { key, _, _ in key != first[0] },
            onRestore: { candidate in rejected.append(candidate.key); return false })
        precondition(rejected == [first[1]], "ineligible work cannot consume the admission slot")
        var admitted: [DormantRuntimeAdmission.Key] = []
        coordinator.schedule(candidates: candidates, limit: 1, now: 101,
            isEligible: { key, _, _ in key != first[0] },
            onRestore: { candidate in admitted.append(candidate.key); return true })
        precondition(admitted == [first[2]], "rejected admission rotates behind untried work")
        coordinator.schedule(candidates: candidates, limit: 1, now: 102,
            isEligible: { key, _, _ in key != first[0] },
            onRestore: { candidate in admitted.append(candidate.key); return true })
        precondition(admitted == [first[2], first[3]], "untried candidates cannot starve")
        coordinator.schedule(candidates: candidates.filter { $0.key == first[1] }, limit: 1, now: 103,
            isEligible: { _, _, _ in true }, onRestore: { candidate in admitted.append(candidate.key); return true })
        precondition(admitted.last == first[1], "rejected admission has no cooldown")
        print("RECOVERY_ADMISSION_PASS bounded batch, rejected admission retry and cooldown")

        // Exact Run retirement is now exclusively covered by the real
        // NativeChatModel recovery and STOP regression suite. This policy
        // has no authority to retire a receipt based on a history snapshot.
    }

    @MainActor static func storageLifecycleTests() async throws {
        let suite = "HermesStorageLifecycle-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HermesStorageLifecycle-" + UUID().uuidString, isDirectory: true)
        let historyRoot = root.appendingPathComponent("history", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let scope = StorageScope(
            instanceID: "lifecycle-instance", accountScope: "lifecycle-account")
        let draft = ChatDraftStore(
            instanceID: scope.instanceID, accountScope: scope.accountScope,
            sessionID: "scope-draft", defaults: defaults)
        draft.save("retired")
        let task = SessionTaskObservation(signals: [.needsVerification])
        precondition(SessionTaskStore.save(
            ["session": task], instanceID: scope.instanceID,
            accountScope: scope.accountScope, defaults: defaults))
        precondition(CreatedSessionRecoveryStore.remember(
            "recovering", instanceID: scope.instanceID,
            accountScope: scope.accountScope, defaults: defaults))
        let completionKey = ScopedKey.completedSessions(scope: scope)
        let acknowledgementKey = ScopedKey.taskAcknowledgements(scope: scope)
        defaults.set(["session"], forKey: completionKey)
        defaults.set(Data("ack".utf8), forKey: acknowledgementKey)
        let clock = SessionRefreshClock(defaults: defaults)
        clock.recordSuccess(scope: scope.displayScope)

        let report = await StorageLifecycle.removeScope(
            scope, defaults: defaults, sessionRefreshClock: clock,
            rootDirectory: root, historyRootDirectory: historyRoot)
        precondition(report.succeeded)
        precondition(draft.load().isEmpty)
        precondition(defaults.stringArray(forKey: completionKey) == nil
                     && defaults.data(forKey: acknowledgementKey) == nil)
        precondition(clock.lastSuccess(scope: scope.displayScope) == nil)
        precondition(SessionTaskStore.load(
            instanceID: scope.instanceID, accountScope: scope.accountScope,
            defaults: defaults).isEmpty)
        precondition(CreatedSessionRecoveryStore.known(
            instanceID: scope.instanceID, accountScope: scope.accountScope,
            defaults: defaults).isEmpty)

        let sessionScope = StorageScope(
            instanceID: "lifecycle-instance", accountScope: "lifecycle-account",
            sessionID: "deleted-session")
        let sessionDraft = ChatDraftStore(
            instanceID: sessionScope.instanceID, accountScope: sessionScope.accountScope,
            sessionID: sessionScope.sessionID!, defaults: defaults)
        sessionDraft.save("deleted")
        ChatReadingPositionStore(
            instanceID: sessionScope.instanceID, accountScope: sessionScope.accountScope,
            sessionID: sessionScope.sessionID!, defaults: defaults).save(
                ChatReadingPosition(rowID: "row", offsetInRow: 1, following: false))
        ChatCellStateStore(
            instanceID: sessionScope.instanceID, accountScope: sessionScope.accountScope,
            sessionID: sessionScope.sessionID!, defaults: defaults).saveCollapsed(["row"])
        let sessionReport = await StorageLifecycle.removeSession(
            sessionScope, defaults: defaults, rootDirectory: root,
            historyRootDirectory: historyRoot)
        precondition(sessionReport.succeeded && sessionDraft.load().isEmpty)
        precondition(ChatReadingPositionStore(
            instanceID: sessionScope.instanceID, accountScope: sessionScope.accountScope,
            sessionID: sessionScope.sessionID!, defaults: defaults).load() == nil)
        precondition(ChatCellStateStore(
            instanceID: sessionScope.instanceID, accountScope: sessionScope.accountScope,
            sessionID: sessionScope.sessionID!, defaults: defaults).loadCollapsed().isEmpty)
        print("STORAGE_LIFECYCLE_PASS scope records, completion, acknowledgement and session cleanup")
    }

    @MainActor static func taskCacheTests() async throws {
        try sessionRecoveryEvidenceTests()
        try await storageLifecycleTests()
        let a = HermesInstance(name: "Cache A", baseURL: "https://task-cache-a.test", backend: .gateway, apiKey: "test-fixture")
        let b = HermesInstance(name: "Cache B", baseURL: "https://task-cache-b.test", backend: .gateway, apiKey: "test-fixture")
        try InstanceStore.save([a, b], credentials: credentials)
        InstanceStore.activeID = a.id
        HermesAPI.heldLists = [a.baseURL, b.baseURL]
        let model = AppState(credentials: credentials)
        func rows() -> [SessionSummary] {
            [.placeholder(id: "a"), .placeholder(id: "b"), .placeholder(id: "c")]
        }
        model.sessions = rows()
        model.setSessionTaskSignals([.needsVerification], for: "a")
        assertTaskSnapshots(model, "initial")
        let revision = model.taskSummaryRevision
        let builds = model.taskDerivationCount
        let homeBuilds = model.homePartitionBuildCount
        for _ in 0..<100 {
            _ = model.sessionTaskSummaries
            _ = model.homeSections(pinnedOnly: true)
            _ = model.homeSections(pinnedOnly: false)
            _ = model.taskSummary(for: "a")
        }
        precondition(model.taskDerivationCount == builds && model.homePartitionBuildCount == homeBuilds,
                     "repeated UI readers must not recompute")
        model.setSessionTaskSignals([.needsVerification], for: "a")
        precondition(model.taskSummaryRevision == revision && model.taskDerivationCount == builds)
        await model.rename(sessionID: "a", title: "renamed")
        assertTaskSnapshots(model, "rename subscript")
        precondition(model.taskSummaryRevision == revision, "rename is not a task change")
        await model.loadModels()
        HermesAPI.confirmedModelHistory = true
        let switched = await model.setModel(model.modelCatalog!.options[0], for: "a")
        HermesAPI.confirmedModelHistory = false
        precondition(switched)
        assertTaskSnapshots(model, "model subscript")
        precondition(model.taskSummaryRevision == revision, "model edit is not a task change")
        await model.togglePin(sessionID: "a")
        assertTaskSnapshots(model, "pin subscript and filter switch")
        precondition(model.homeSections(pinnedOnly: true).attention.map(\.id) == ["a"])
        // Batch paths perform local mutation before awaiting a controlled refresh.
        let batchPin = Task { await model.setPinned(true, ids: ["b", "c"]) }
        await spin { HermesAPI.pendingLists[a.baseURL] != nil }
        assertTaskSnapshots(model, "batch pin subscript")
        precondition(model.homeSections(pinnedOnly: true).recent.count == 0)
        precondition(model.homeSections(pinnedOnly: true).pinned.count == 2)
        HermesAPI.pendingLists.removeValue(forKey: a.baseURL)!.resume(returning: model.sessions)
        _ = await batchPin.value
        assertTaskSnapshots(model, "refresh whole table")
        await model.delete(sessionID: "c")
        assertTaskSnapshots(model, "single delete removeAll")
        precondition(model.taskSummary(for: "c") == nil)
        await model.archive(sessionID: "b")
        assertTaskSnapshots(model, "single archive removeAll")
        model.sessions = rows()
        _ = model.homeSections(pinnedOnly: false)
        let batchDelete = Task { await model.deleteSessions(ids: ["b", "c"]) }
        await spin { HermesAPI.pendingLists[a.baseURL] != nil }
        assertTaskSnapshots(model, "batch delete removeAll")
        precondition(model.sessions.map(\.id) == ["a"])
        HermesAPI.pendingLists.removeValue(forKey: a.baseURL)!.resume(returning: model.sessions)
        _ = await batchDelete.value
        model.sessions = rows()
        _ = model.homeSections(pinnedOnly: false)
        let batchArchive = Task { await model.archiveSessions(ids: ["b", "c"]) }
        await spin { HermesAPI.pendingLists[a.baseURL] != nil }
        assertTaskSnapshots(model, "batch archive removeAll")
        HermesAPI.pendingLists.removeValue(forKey: a.baseURL)!.resume(returning: model.sessions)
        _ = await batchArchive.value
        // No live row for this observation: prune + list replacement must be one lazy derivation.
        model.setSessionTaskSignals([.recoveryIssue], for: "gone")
        _ = model.sessionTaskSummaries
        let beforeRefresh = model.taskDerivationCount
        let refresh = Task { await model.refresh() }
        await spin { HermesAPI.pendingLists[a.baseURL] != nil }
        HermesAPI.pendingLists.removeValue(forKey: a.baseURL)!.resume(returning: rows())
        await refresh.value
        assertTaskSnapshots(model, "prune plus refresh")
        precondition(model.taskDerivationCount == beforeRefresh + 1,
                     "prune and sessions replacement coalesce before read")
        model.setSessionTaskSignals([.recoveryIssue], for: "a")
        _ = model.sessionTaskSummaries
        model.switchTo(1)
        assertTaskSnapshots(model, "instance switch whole table")
        await spin { HermesAPI.pendingLists[b.baseURL] != nil }
        HermesAPI.pendingLists.removeValue(forKey: b.baseURL)!.resume(returning: rows())
        await spin { !model.loadingSessions }
        assertTaskSnapshots(model, "instance refresh")
        precondition(model.sessionTaskObservations.isEmpty)
        model.setSessionTaskSignals([.needsVerification], for: "a")
        _ = model.sessionTaskSummaries
        await model.clearCachedHistory()
        assertTaskSnapshots(model, "clear cache observations")
        precondition(model.sessionTaskObservations.isEmpty)
        model.setSessionTaskSignals([.waitingForApproval], for: "a")
        _ = model.sessionTaskSummaries
        let priorScope = model.historyAccountScope
        let login = Task { await model.updateGatewayAPIKey("rotated-fixture-key") }
        await spin { HermesAPI.pendingLists[b.baseURL] != nil }
        precondition(model.historyAccountScope == priorScope,
                     "do not retire local data before authenticating the new key")
        HermesAPI.pendingLists.removeValue(forKey: b.baseURL)!.resume(returning: rows())
        await spin { model.historyAccountScope != priorScope && HermesAPI.pendingLists[b.baseURL] != nil }
        assertTaskSnapshots(model, "account rotation whole table")
        precondition(model.historyAccountScope != priorScope && model.sessionTaskObservations.isEmpty)
        HermesAPI.pendingLists.removeValue(forKey: b.baseURL)!.resume(returning: rows())
        await login.value
        model.sessions = [.placeholder(id: "dup"), .placeholder(id: "dup")]
        model.setSessionTaskSignals([.needsVerification], for: "dup")
        assertTaskSnapshots(model, "duplicate IDs")
        HermesAPI.heldLists = []
        print("TASK_CACHE_PASS all 11 sessions mutation paths and observation lifecycle")
    }
}
