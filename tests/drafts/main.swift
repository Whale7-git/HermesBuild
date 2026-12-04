import Foundation

@main struct DraftTests {
    static func main() throws {
        let suite = "HermesDraftTests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        let a = ChatDraftStore(instanceID:"https://one/",sessionID:"session",defaults:defaults)
        precondition(a.load().isEmpty)
        a.save("  draft\n草稿 🔐  ")
        precondition(ChatDraftStore(instanceID:"https://one/",sessionID:"session",defaults:defaults).load() == "  draft\n草稿 🔐  ")
        precondition(ChatDraftStore(instanceID:"https://two/",sessionID:"session",defaults:defaults).load().isEmpty)
        precondition(ChatDraftStore(instanceID:"https://one/",sessionID:"other",defaults:defaults).load().isEmpty)
        let collisionA = ChatDraftStore(instanceID:"a:b",sessionID:"c",defaults:defaults)
        let collisionB = ChatDraftStore(instanceID:"a",sessionID:"b:c",defaults:defaults)
        collisionA.save("value")
        precondition(collisionB.load().isEmpty)
        a.save("")
        precondition(a.load().isEmpty && collisionA.load() == "value")
        // ---- A06: v2 按 [instanceID, accountScope, sessionID] 隔离 ----
        let accountOne = ChatDraftStore(instanceID:"https://one/",accountScope:"acct-1",sessionID:"session",defaults:defaults)
        let accountTwo = ChatDraftStore(instanceID:"https://one/",accountScope:"acct-2",sessionID:"session",defaults:defaults)
        precondition(accountOne.load().isEmpty && accountTwo.load().isEmpty, "v2 starts empty per account")
        accountOne.save("账号一的草稿")
        precondition(accountOne.load() == "账号一的草稿", "v2 round-trip within one account")
        precondition(accountTwo.load().isEmpty, "同 instanceID+sessionID 不同 accountScope 互不可见")
        let queued = Data("complete queued payload".utf8)
        accountOne.saveQueued(queued)
        accountTwo.saveQueued(Data("another account".utf8))
        precondition(accountOne.loadQueued() == queued, "queued payload survives recreation")
        ChatDraftStore.removeAll(instanceID: "https://one/", accountScope: "acct-1", defaults: defaults)
        precondition(accountOne.loadQueued() == nil && accountOne.load().isEmpty,
                     "account cleanup removes both draft and queued payload")
        precondition(accountTwo.loadQueued() != nil, "queue cleanup never crosses accounts")
        accountTwo.remove()
        precondition(accountTwo.loadQueued() == nil, "deleting one session removes its queued payload")
        accountOne.save("账号一的草稿")
        let tupleCollisionA = ChatDraftStore(instanceID:"a:b",accountScope:"c",sessionID:"d",defaults:defaults)
        let tupleCollisionB = ChatDraftStore(instanceID:"a",accountScope:"b:c",sessionID:"d",defaults:defaults)
        tupleCollisionA.save("left")
        precondition(tupleCollisionB.load().isEmpty, "v2 tuple encoding resists delimiter collisions")
        // load 绝不回退读 v1：v1 里有旧草稿，v2 也必须读不到。
        let legacyOnly = ChatDraftStore(instanceID:"https://one/",sessionID:"session",defaults:defaults)
        legacyOnly.save("旧的 v1 草稿")
        let freshAccount = ChatDraftStore(instanceID:"https://one/",accountScope:"acct-3",sessionID:"session",defaults:defaults)
        precondition(freshAccount.load().isEmpty, "v2 load must never fall back to the v1 key")
        precondition(accountOne.load() == "账号一的草稿", "a stale v1 draft does not overwrite the account's own v2 draft")
        // save 非 nil legacyBaseURL 时删除对应 v1 键；不带 legacyBaseURL 不碰 v1。
        let legacyV1 = ChatDraftStore(instanceID:"https://legacy/",sessionID:"session",defaults:defaults)
        legacyV1.save("旧的 v1 草稿")
        let migrator = ChatDraftStore(instanceID:"https://legacy/",accountScope:"acct-9",sessionID:"session",legacyBaseURL:"https://legacy/",defaults:defaults)
        migrator.save("迁移后的草稿")
        precondition(migrator.load() == "迁移后的草稿", "v2 with legacyBaseURL round-trips")
        precondition(legacyV1.load().isEmpty, "saving a v2 draft with legacyBaseURL removes the matching v1 key")
        legacyV1.save("又写了 v1")
        let plainV2 = ChatDraftStore(instanceID:"https://legacy/",accountScope:"acct-9",sessionID:"session",defaults:defaults)
        plainV2.save("不带迁移的保存")
        precondition(plainV2.load() == "不带迁移的保存", "v2 without legacyBaseURL saves normally")
        precondition(legacyV1.load() == "又写了 v1", "v2 save without legacyBaseURL must not touch v1 keys")
        // The retired connection may supply an inert Gateway address. Stable
        // instance metadata, rather than that address, locates the old draft.
        let retiredID = UUID()
        let retiredBaseURL = "https://retired-webui.example/root/"
        let retiredMetadata = try JSONSerialization.data(withJSONObject: [
            "id": retiredID.uuidString, "name": "Retired WebUI",
            "baseURL": retiredBaseURL
        ])
        let retiredInstance = try JSONDecoder().decode(HermesInstance.self, from: retiredMetadata)
        precondition(retiredInstance.backend == .webui && retiredInstance.baseURL == retiredBaseURL,
                     "an original record without backend decodes as a retired WebUI instance")
        let retiredScope = ChatHistoryIdentity.instanceID(id: retiredInstance.id,
                                                           baseURL: retiredInstance.baseURL)
        let retiredV1 = ChatDraftStore(instanceID: retiredBaseURL, sessionID: "retired-session",
                                       defaults: defaults)
        let unrelatedV1 = ChatDraftStore(instanceID: "https://other-webui.example/", sessionID: "retired-session",
                                         defaults: defaults)
        retiredV1.save("retired legacy draft")
        unrelatedV1.save("unrelated legacy draft")
        let retiredV2 = ChatDraftStore(instanceID: retiredScope, accountScope: "retired-account",
                                       sessionID: "retired-session",
                                       legacyBaseURL: HermesInstance.invalidPlaceholderBaseURL,
                                       defaults: defaults)
        precondition(retiredV2.load().isEmpty, "retired migration never reads an account-less draft into an account")
        retiredV2.save("new account-scoped draft")
        precondition(retiredV1.load().isEmpty, "saving one retired session clears its exact original v1 key")
        precondition(unrelatedV1.load() == "unrelated legacy draft",
                     "retired single-session migration preserves other instances")
        retiredV1.save("retired legacy draft for deletion")
        ChatDraftStore.removeSession(instanceID: retiredScope, accountScope: "retired-account",
                                     sessionID: "retired-session", defaults: defaults)
        precondition(retiredV1.load().isEmpty && retiredV2.load().isEmpty,
                     "single-session deletion clears both the v1 source and current account-scoped value")
        precondition(unrelatedV1.load() == "unrelated legacy draft",
                     "single-session deletion preserves another instance")
        precondition(retiredV2.loadAttachmentDraft().value == nil,
                     "legacy draft lookup cannot alter the attachment namespace")
        // ---- v1 两参数 init 行为完全不变 ----
        let v1 = ChatDraftStore(instanceID:"https://v1/",sessionID:"s",defaults:defaults)
        precondition(v1.load().isEmpty, "v1 starts empty")
        v1.save("v1 草稿")
        precondition(ChatDraftStore(instanceID:"https://v1/",sessionID:"s",defaults:defaults).load() == "v1 草稿", "v1 round-trip unchanged")
        precondition(ChatDraftStore(instanceID:"https://v1/",sessionID:"other",defaults:defaults).load().isEmpty, "v1 session isolation unchanged")
        precondition(ChatDraftStore(instanceID:"https://v1x/",sessionID:"s",defaults:defaults).load().isEmpty, "v1 instance isolation unchanged")
        v1.save("")
        precondition(v1.load().isEmpty && ChatDraftStore(instanceID:"https://v1/",sessionID:"other",defaults:defaults).load().isEmpty, "v1 clear unchanged")

        // build158: a single-instance cleanup must never remove another
        // host's unscoped v1 draft. The stable identity is [UUID, baseURL].
        let firstLegacy = ChatDraftStore(instanceID: "https://one/", sessionID: "session",
                                          defaults: defaults)
        let unrelatedLegacy = ChatDraftStore(instanceID: "https://elsewhere/", sessionID: "session",
                                              defaults: defaults)
        firstLegacy.save("A old draft")
        unrelatedLegacy.save("B old draft")
        let stableA = try JSONEncoder().encode([UUID().uuidString, "https://one/"])
            .base64EncodedString()
        let legacyCleanup = ChatDraftStore.removeAll(instanceID: stableA, accountScope: "acct-1",
                                                       defaults: defaults)
        precondition(legacyCleanup.succeeded && firstLegacy.load().isEmpty,
                     "target host legacy v1 records are removed")
        precondition(unrelatedLegacy.load() == "B old draft",
                     "deleting host A must preserve host B legacy v1 drafts")

        // ---- verified file store, scope isolation and one-way migration ----
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HermesDraftFiles-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = LocalDataFileStore(instanceID: "instance", accountScope: "acct-1",
                                      sessionID: "session", rootDirectory: root)
        let fileDraft = ChatDraftStore(instanceID: "instance", accountScope: "acct-1",
                                       sessionID: "session", fileStore: file)
        precondition(fileDraft.save("第一版").succeeded)
        precondition(fileDraft.load() == "第一版")
        precondition(fileDraft.save("覆盖后").succeeded)
        precondition(fileDraft.load() == "覆盖后", "atomic replacement persists the newest draft")
        let queue = Data("verified queue".utf8)
        precondition(fileDraft.saveQueued(queue).succeeded)
        precondition(fileDraft.loadQueued() == queue)
        precondition(!fileDraft.saveQueued(Data()).succeeded, "empty queue never overwrites a valid value")
        precondition(fileDraft.loadQueued() == queue)

        let sameAccount = ChatDraftStore(instanceID: "instance", accountScope: "acct-1",
                                         sessionID: "other", fileStore: LocalDataFileStore(
                                            instanceID: "instance", accountScope: "acct-1",
                                            sessionID: "other", rootDirectory: root))
        let otherAccount = ChatDraftStore(instanceID: "instance", accountScope: "acct-2",
                                          sessionID: "session", fileStore: LocalDataFileStore(
                                            instanceID: "instance", accountScope: "acct-2",
                                            sessionID: "session", rootDirectory: root))
        precondition(sameAccount.load().isEmpty && otherAccount.load().isEmpty)
        sameAccount.save("另一个会话")
        otherAccount.save("另一个账号")
        precondition(fileDraft.load() == "覆盖后")
        precondition(sameAccount.load() == "另一个会话")
        precondition(otherAccount.load() == "另一个账号")

        let migratedKeyStore = ChatDraftStore(instanceID: "legacy-instance", accountScope: "acct-9",
                                              sessionID: "legacy-session", defaults: defaults)
        migratedKeyStore.save("待迁移草稿")
        migratedKeyStore.saveQueued(Data("待迁移队列".utf8))
        let migrationRoot = root.appendingPathComponent("migration", isDirectory: true)
        let migratedFile = LocalDataFileStore(instanceID: "legacy-instance", accountScope: "acct-9",
                                              sessionID: "legacy-session", rootDirectory: migrationRoot)
        let migrated = ChatDraftStore(instanceID: "legacy-instance", accountScope: "acct-9",
                                      sessionID: "legacy-session", defaults: defaults,
                                      fileStore: migratedFile)
        precondition(migrated.load() == "待迁移草稿")
        precondition(migrated.loadQueued() == Data("待迁移队列".utf8))
        precondition(migrated.load() == "待迁移草稿", "migration source is removed only after file read-back")

        // Discovery is written before the durable original POST or receipt,
        // independent of UI observation publication.
        let discovery = LocalDataFileStore(instanceID: "discover", accountScope: "one",
            sessionID: "s", rootDirectory: root)
        let otherDiscovery = LocalDataFileStore(instanceID: "discover", accountScope: "two",
            sessionID: "s", rootDirectory: root)
        precondition(discovery.savePending(Data([1])).succeeded)
        precondition(LocalDataFileStore.recoverySessions(instanceID: "discover",
            accountScope: "one", rootDirectory: root) == ["s"])
        precondition(LocalDataFileStore.recoverySessions(instanceID: "discover",
            accountScope: "two", rootDirectory: root).isEmpty)
        precondition(discovery.saveActiveRun(Data([2])).succeeded)
        precondition(discovery.savePending(nil).succeeded)
        precondition(LocalDataFileStore.recoverySessions(instanceID: "discover",
            accountScope: "one", rootDirectory: root) == ["s"])
        precondition(otherDiscovery.savePending(Data([3])).succeeded)
        precondition(discovery.saveActiveRun(nil).succeeded)
        precondition(LocalDataFileStore.recoverySessions(instanceID: "discover",
            accountScope: "one", rootDirectory: root).isEmpty)
        precondition(LocalDataFileStore.recoverySessions(instanceID: "discover",
            accountScope: "two", rootDirectory: root) == ["s"])

        // Discovery must distinguish an empty first launch, an invalid
        // root, and a damaged marker without hiding other valid receipts.
        let missingDiscovery = LocalDataFileStore.inspectRecoverySessions(instanceID: "discover",
            accountScope: "one", rootDirectory: root.appendingPathComponent("missing-index-root"))
        precondition(missingDiscovery.isHealthy && missingDiscovery.sessions.isEmpty)
        let brokenDiscovery = LocalDataFileStore(instanceID: "discover", accountScope: "two",
            sessionID: "broken", rootDirectory: root)
        precondition(brokenDiscovery.savePending(Data([4])).succeeded)
        try Data("invalid marker".utf8).write(to: brokenDiscovery.recoveryIndexURL)
        let partialDiscovery = LocalDataFileStore.inspectRecoverySessions(instanceID: "discover",
            accountScope: "two", rootDirectory: root)
        precondition(!partialDiscovery.isHealthy && partialDiscovery.corruptMarkers == 1)
        precondition(partialDiscovery.sessions == ["s"])
        precondition(FileManager.default.fileExists(atPath: brokenDiscovery.pendingURL.path))
        let indexRootFile = root.appendingPathComponent("index-root-file")
        try Data([1]).write(to: indexRootFile)
        let unreadableDiscovery = LocalDataFileStore.inspectRecoverySessions(instanceID: "discover",
            accountScope: "two", rootDirectory: indexRootFile)
        precondition(unreadableDiscovery.directoryUnreadable && !unreadableDiscovery.isHealthy)

        let stats = LocalDataFileStore.statistics(instanceID: "instance", accountScope: "acct-1",
                                                  rootDirectory: root)
        precondition(stats.files >= 3 && stats.payloadBytes > 0 && stats.isHealthy)
        let unavailableStats = LocalDataFileStore.statistics(instanceID: "instance",
            accountScope: "acct-1", rootDirectory: indexRootFile)
        precondition(unavailableStats.directoryUnreadable && !unavailableStats.isHealthy,
                     "invalid root is not healthy empty storage")
        let missingStats = LocalDataFileStore.statistics(instanceID: "instance",
            accountScope: "acct-1", rootDirectory: root.appendingPathComponent("not-created"))
        precondition(missingStats.isHealthy && missingStats.files == 0)
        let inaccessible = LocalDataFileStore(instanceID: "instance", accountScope: "acct-1",
            sessionID: "unreadable", rootDirectory: indexRootFile)
        precondition(!inaccessible.loadPending().result.succeeded,
                     "an invalid receipt directory cannot prove the POST was absent")
        precondition(!inaccessible.loadDraft().result.succeeded && !inaccessible.loadQueue().result.succeeded,
                     "unavailable draft and queue files are not empty healthy records")
        precondition(!inaccessible.savePending(nil).succeeded && !inaccessible.saveActiveRun(nil).succeeded,
                     "unavailable receipt directory cannot acknowledge deletion")
        let largeDraft = LocalDataFileStore(instanceID: "stats", accountScope: "account",
            sessionID: "large", rootDirectory: root)
        let largePayload = Data(repeating: 42, count: 16 * 1024 * 1024 + 1)
        precondition(largeDraft.saveAttachmentDraft(largePayload).succeeded)
        let largeStats = LocalDataFileStore.statistics(instanceID: "stats",
            accountScope: "account", rootDirectory: root)
        precondition(largeStats.isHealthy && largeStats.files == 1 &&
                     largeStats.payloadBytes == Int64(largePayload.count),
                     "attachment data uses its own size budget, not the queue limit")

        // A corrupt envelope is rejected and remains a visible failure; it is
        // never silently treated as an empty draft.
        let corruptRoot = root.appendingPathComponent("corrupt", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptRoot, withIntermediateDirectories: true)
        let corruptStore = LocalDataFileStore(instanceID: "corrupt", accountScope: "acct",
                                              sessionID: "session", rootDirectory: corruptRoot)
        try Data("not-json".utf8).write(to: corruptStore.draftURL)
        let corrupt = corruptStore.loadDraft()
        precondition(corrupt.value == nil && corrupt.result.failure == .corruptFile)
        precondition(corruptStore.saveDraft("repaired").succeeded)
        precondition(corruptStore.loadDraft().value == "repaired",
                     "a verified replacement repairs a corrupt envelope")

        // An existing path that is a file cannot be enumerated as a directory.
        // Cleanup must report failure rather than claim it had nothing to do.
        let unreadableRoot = root.appendingPathComponent("not-directory")
        try Data("file".utf8).write(to: unreadableRoot)
        let cleanupFailure = LocalDataFileStore.removeAll(instanceID: "instance",
            accountScope: "acct-1", rootDirectory: unreadableRoot)
        precondition(cleanupFailure.failure == .diskWrite,
                     "unreadable cleanup root is reported as a failure")

        // Terminal reply archives are immutable, individually durable, and
        // independently scoped; no new turn can consume the previous one.
        let archiveA = StoredRunArchive(runID: "run-a", payload: Data("first reply".utf8))
        let archiveB = StoredRunArchive(runID: "run-b", payload: Data("second reply".utf8))
        precondition(fileDraft.saveRunArchive(archiveA).succeeded)
        precondition(fileDraft.saveRunArchive(archiveB).succeeded)
        precondition(fileDraft.saveRunArchive(archiveA).succeeded, "same archive is idempotent")
        let reopened = LocalDataFileStore(instanceID: "instance", accountScope: "acct-1",
            sessionID: "session", rootDirectory: root)
        precondition(reopened.loadRunArchives().result.succeeded)
        precondition(Set(reopened.loadRunArchives().value.map { $0.runID }) == ["run-a", "run-b"])
        precondition(!reopened.saveRunArchive(StoredRunArchive(runID: archiveA.runID, payload: archiveB.payload)).succeeded,
                     "a contradictory replacement cannot destroy the archived reply")
        precondition(reopened.loadRunArchives().value.contains(archiveA))
        precondition(otherAccount.loadRunArchives().value.isEmpty)
        precondition(sameAccount.loadRunArchives().value.isEmpty)
        precondition(otherAccount.saveRunArchive(archiveA).succeeded)
        let injected = LocalDataFileStore(instanceID: "instance", accountScope: "acct-1",
            sessionID: "session", rootDirectory: root, destinationReadBackVerifier: { _, _ in false })
        let archiveC = StoredRunArchive(runID: "run-c", payload: Data("third reply".utf8))
        precondition(!injected.saveRunArchive(archiveC).succeeded)
        precondition(reopened.loadRunArchives().value.contains(archiveA) && reopened.loadRunArchives().value.contains(archiveB))
        precondition(!reopened.loadRunArchives().value.contains(archiveC))
        precondition(reopened.removeRunArchive(runID: archiveA.runID).succeeded)
        precondition(reopened.loadRunArchives().value == [archiveB])
        try Data("corrupt".utf8).write(to: reopened.runArchiveURL(runID: archiveC.runID))
        precondition(!reopened.loadRunArchives().result.succeeded)
        precondition(reopened.loadRunArchives().value == [archiveB], "readable sibling survives corrupt archive")
        precondition(!reopened.saveRunArchive(archiveC).succeeded)
        precondition(!reopened.removeRunArchive(runID: archiveC.runID).succeeded)
        precondition(!fileDraft.validateStoredData().succeeded)

        ChatDraftStore.removeAll(instanceID: "instance", accountScope: "acct-1",
                                 defaults: defaults, fileRootDirectory: root)
        precondition(reopened.loadRunArchives().result.succeeded && reopened.loadRunArchives().value.isEmpty)
        precondition(otherAccount.loadRunArchives().value == [archiveA], "archive cleanup is scoped")
        print("RUN_ARCHIVE_PASS multi-run persistence, immutable handoff, readback failure, corruption and isolation")

        // Shared scope encoders must retain the exact bytes of every prior key
        // and digest. These fixtures are deliberately constants, not recomputed
        // with the production helper under test.
        precondition(
            ScopedKey.legacyTuple(["instance", "account", "session"])
                == "WyJpbnN0YW5jZSIsImFjY291bnQiLCJzZXNzaW9uIl0=",
            "legacy tuple bytes remain stable")
        precondition(
            ScopedKey.legacyDigest(["instance", "account", "session"])
                == "ac1f2c4515770d9d54134c3e79479e96",
            "legacy FNV digest remains stable")
        precondition(
            ScopedKey.legacyDigest(Data(
                ScopedKey.legacyTuple(["instance", "account", "session"]).utf8))
                == "6fad9749d42f72bbdf867c951dd7e8f8",
            "encoded tuple string digest remains stable")
        precondition(
            StorageScope(instanceID: "instance", accountScope: "account",
                         sessionID: "session").sessionHash
                == "ac1f2c4515770d9d54134c3e79479e96",
            "session file keys keep their JSON component digest bytes")

        // Account cleanup must recognize every suffix, including the two
        // record kinds that were previously skipped (attachments and pause).
        let cleanupInstance = "suffix-cleanup-instance"
        let cleanupAccount = "suffix-cleanup-account"
        let suffixStore = ChatDraftStore(
            instanceID: cleanupInstance, accountScope: cleanupAccount,
            sessionID: "suffix-session", defaults: defaults)
        let keepStore = ChatDraftStore(
            instanceID: cleanupInstance, accountScope: "keep-account",
            sessionID: "suffix-session", defaults: defaults)
        suffixStore.save("draft")
        suffixStore.saveQueued(Data("queue".utf8))
        suffixStore.savePending(Data("pending".utf8))
        suffixStore.saveActiveRun(Data("active".utf8))
        suffixStore.saveCheckpoint(Data("checkpoint".utf8))
        suffixStore.saveRunOutcome(Data("outcome".utf8))
        suffixStore.saveRunArchive(StoredRunArchive(runID: "run", payload: Data("archive".utf8)))
        suffixStore.saveAttachmentDraft(Data("attachments".utf8))
        suffixStore.saveQueueUserPaused(true)
        keepStore.saveAttachmentDraft(Data("kept".utf8))
        keepStore.saveQueueUserPaused(true)
        ChatDraftStore.removeAll(
            instanceID: cleanupInstance, accountScope: cleanupAccount,
            defaults: defaults, fileRootDirectory: root)
        precondition(suffixStore.load().isEmpty && suffixStore.loadQueued() == nil
                     && suffixStore.loadPending().value == nil
                     && suffixStore.loadActiveRun().value == nil
                     && suffixStore.loadCheckpoint().value == nil
                     && suffixStore.loadRunOutcome().value == nil
                     && suffixStore.loadRunArchives().value.isEmpty
                     && suffixStore.loadAttachmentDraft().value == nil
                     && !suffixStore.loadQueueUserPaused(),
                     "account cleanup removes every draft-record suffix")
        precondition(keepStore.loadAttachmentDraft().value == Data("kept".utf8)
                     && keepStore.loadQueueUserPaused(),
                     "account cleanup preserves every peer suffix")

        // A failed backup move must stay reportable rather than claiming the
        // previous bytes were protected.
        let backup = root.appendingPathComponent("preserve-backup-source")
        let blockedDirectory = root.appendingPathComponent("not-a-directory")
        try Data("backup".utf8).write(to: backup)
        try Data("blocked".utf8).write(to: blockedDirectory)
        precondition(
            !LocalDataFileStore.preserveBackup(
                backup, for: root.appendingPathComponent("target"), in: blockedDirectory),
            "failed backup preservation returns false")

        precondition(fileDraft.load().isEmpty && fileDraft.loadQueued() == nil)
        precondition(otherAccount.load() == "另一个账号", "account cleanup never crosses namespaces")
        print("DRAFT_PASS round-trip, file verification, atomic overwrite, migration, corruption and scope isolation")
    }
}
