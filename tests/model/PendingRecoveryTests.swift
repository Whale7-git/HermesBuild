import Foundation

private final class AtomicReadBackCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }

    func count() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

@MainActor final class PendingRecoveryService: NativeChatService {
    var rows: [[String: Any]] = [["id": "old", "role": "user", "content": "same"]]
    var offset = 0
    /// Simulate the backend's 60-raw-record history window.
    var historyPageLimit: Int?
    var historyPageCalls = 0
    var historyCalls = 0
    var appendHeadOnOlderPage = false
    var failOlderPageOnce = false
    var active: String?
    var statusUnknown = false
    var terminalReplyOutput: String?
    func runTerminalOutput(sessionID: String, runID: String) -> String? { terminalReplyOutput }
    var unavailableRunID: String?
    var allowUserRelease = false
    var releasedRunIDs = Set<String>()
    func wasMissingRunReleased(sessionID: String, runID: String) -> Bool {
        sessionID == "test" && releasedRunIDs.contains(runID)
    }
    var userReleaseCalls = 0
    var readOnly = false
    var failHistory = false
    var failHistoryAfterProbe = false
    var rowsAfterProbe: [[String: Any]]?
    var failStart = true
    var completeEachSubmission = false
    var carriesRunSubmissionIdentity = false
    var separatesRunAndHistory = false
    func fetchSessionRunEvidence(sessionID: String) async throws -> SessionRunEvidence {
        SessionRunEvidence(sessionID: sessionID,
            evidence: statusUnknown ? .unknown : (active.map(ActiveRunEvidence.active) ?? .absent),
            pendingControls: nil, unavailableRunID: unavailableRunID)
    }
    var receivedKeys: [String?] = []
    var beforeStart: (() -> Void)?
    var echoesAdmissionSession = true
    var holdNextProbe = false
    var pendingProbe: CheckedContinuation<ActiveRunProbe, Never>?
    var historyWait: CheckedContinuation<ChatSnapshot, Error>?
    var holdHistory = false
    var startCalls = 0
    var sent: [(String, [ChatAttachmentPayload])] = []
    var probeResults: [ActiveRunProbe] = [.unknown]
    var probeCalls = 0
    var streamCursors: [String?] = []

    func history(sessionID: String, before: Int?) async throws -> ChatSnapshot {
        historyCalls += 1
        if failHistory { throw URLError(.notConnectedToInternet) }
        var visibleRows = rows
        var pageOffset = offset
        if let limit = historyPageLimit {
            let upper = min(before ?? (offset + rows.count), offset + rows.count)
            let lower = max(offset, upper - limit)
            visibleRows = Array(rows[(lower - offset)..<(upper - offset)])
            pageOffset = lower
            if before != nil {
                historyPageCalls += 1
                if failOlderPageOnce {
                    failOlderPageOnce = false
                    throw URLError(.networkConnectionLost)
                }
                // Simulates a concurrent append during history lookback.
                if appendHeadOnOlderPage {
                    appendHeadOnOlderPage = false
                    rows.append(["id": "concurrent", "role": "assistant", "content": "other reply"])
                }
            }
        }
        let snapshot = try ChatSnapshot(data: JSONSerialization.data(withJSONObject: [
            "session_id": sessionID, "messages": visibleRows, "_messages_offset": pageOffset,
            "read_only": readOnly, "active_stream_id": active as Any? ?? NSNull()
        ]), runStatusUnknown: statusUnknown, unavailableRunID: unavailableRunID)
        if holdHistory { return try await withCheckedThrowingContinuation { historyWait = $0 } }
        return snapshot
    }
    func startNativeTurn(sessionID: String, text: String) async throws -> String {
        try await startNativeTurn(sessionID: sessionID, text: text, attachments: [])
    }
    func releaseMissingRunAfterUserConfirmation(sessionID: String, runID: String) async throws -> Bool {
        userReleaseCalls += 1
        guard allowUserRelease, sessionID == "test", runID == unavailableRunID,
              active == nil else { return false }
        statusUnknown = false
        unavailableRunID = nil
        releasedRunIDs.insert(runID)
        return true
    }
    func probeActiveRun(sessionID: String, runID: String) async throws -> ActiveRunProbe {
        probeCalls += 1
        if holdNextProbe {
            holdNextProbe = false
            return await withCheckedContinuation { pendingProbe = $0 }
        }
        if failHistoryAfterProbe { failHistory = true }
        if let rowsAfterProbe { rows = rowsAfterProbe }
        return probeResults.count > 1 ? probeResults.removeFirst() : (probeResults.first ?? .unknown)
    }
    func startNativeTurn(sessionID: String, text: String, attachments: [ChatAttachmentPayload]) async throws -> String {
        startCalls += 1
        sent.append((text, attachments))
        if failStart { throw URLError(.networkConnectionLost) }
        let run = completeEachSubmission ? "run-\(startCalls)" : "accepted"
        active = run
        return run
    }
    func startNativeTurn(sessionID: String, text: String, attachments: [ChatAttachmentPayload],
                         reasoningEffort: String?, submissionKey: String?) async throws -> String {
        receivedKeys.append(submissionKey)
        beforeStart?()
        return try await startNativeTurn(sessionID: sessionID, text: text, attachments: attachments)
    }
    func startAdmittedNativeTurn(sessionID: String, text: String,
        attachments: [ChatAttachmentPayload], reasoningEffort: String?,
        submissionKey: String?, replayingSince: Double?,
        isCurrent: @MainActor () -> Bool) async throws -> AdmittedRunReceipt {
        guard replayingSince == nil else { throw NativeChatServiceError.replayUnavailable }
        guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
        let run = try await startNativeTurn(sessionID: sessionID, text: text,
            attachments: attachments, reasoningEffort: reasoningEffort, submissionKey: submissionKey)
        return AdmittedRunReceipt(runID: run, sessionVerified: echoesAdmissionSession)
    }

    func streamNativeTurn(streamID: String, lastEventID: String?, onFrame: (SSEFrame) async throws -> Bool) async throws {
        streamCursors.append(lastEventID)
        if completeEachSubmission {
            precondition(active == streamID)
            let answer = "answer for " + streamID
            let token = try JSONSerialization.data(withJSONObject: ["text": answer])
            if try await onFrame(SSEFrame(event: "token", data: String(decoding: token, as: UTF8.self), id: "1")) { return }
            active = nil
            let end = try JSONSerialization.data(withJSONObject: ["status": "completed", "output": answer])
            _ = try await onFrame(SSEFrame(event: "stream_end", data: String(decoding: end, as: UTF8.self), id: "2"))
            return
        }
        try await Task.sleep(nanoseconds: 30_000_000_000)
    }
    func stopNativeTurn(streamID: String) async throws { active = nil }
}

extension ModelTests {
    @MainActor static func recoveredQueueHandoffTests() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        do {
            let scope = "legacy-fifo"
            let files = LocalDataFileStore(instanceID: scope, accountScope: "account",
                sessionID: "test", rootDirectory: root)
            let store = ChatDraftStore(instanceID: scope, accountScope: "account",
                sessionID: "test", fileStore: files)
            var previous = ChatQueuedTurn(id: "old", text: "older request", attachments: [],
                composerText: "older request", origin: .userInput, automaticAfterStreamID: nil,
                delivery: .submitting, knownIDs: ["existing"], submittedAt: 100,
                submissionKey: "older-request-key", admittedAt: 99)
            previous.keyedReplayAttempts = 1
            let next = ChatQueuedTurn(id: "next", text: "next request", attachments: [],
                composerText: "next request", origin: .userInput, automaticAfterStreamID: nil,
                submissionKey: "next-request-key", admittedAt: 102)
            let encoded = ChatSendQueueCodec.encode([previous, next])!
            precondition(store.saveQueued(encoded).succeeded)

            let service = PendingRecoveryService()
            service.carriesRunSubmissionIdentity = true
            service.separatesRunAndHistory = true
            service.rows = [
                ["id": "existing", "role": "assistant", "content": "previous reply", "timestamp": 90],
                ["id": "request", "role": "user", "content": previous.text, "timestamp": 101],
                ["id": "answer", "role": "assistant", "content": "answer", "timestamp": 102]
            ]
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await model.load()
            precondition(model.queuedTurns.first?.delivery == .uncertain &&
                         model.queuedTurns.first?.keyedReplayAttempts == 1 &&
                         model.pendingSend?.historyEnd == nil && !model.pendingDeliveryIsVerified &&
                         model.queueRecoveryPaused && service.startCalls == 0,
                         "a recovered replay must preserve its attempt budget and original uncertainty delivery=\(String(describing: model.queuedTurns.first?.delivery)) attempts=\(String(describing: model.queuedTurns.first?.keyedReplayAttempts)) historyEnd=\(String(describing: model.pendingSend?.historyEnd)) verified=\(model.pendingDeliveryIsVerified) paused=\(model.queueRecoveryPaused) calls=\(service.startCalls)")
            let offer = model.pendingEndConfirmation!
            precondition(offer.candidate?.user.id == "request" && offer.candidate?.reply.id == "answer")

            service.rows[2]["content"] = "changed answer"
            let rejected = await model.confirmDeliveredPendingEndedLocally(expected: offer)
            precondition(!rejected && model.pendingSend?.submissionKey == previous.submissionKey &&
                         service.startCalls == 0, "a changed confirmation must retain the old request")

            await model.load()
            let updated = model.pendingEndConfirmation!
            let recovered = await model.confirmDeliveredPendingEndedLocally(expected: updated)
            precondition(recovered && !model.queueRecoveryPaused && model.queueUserPaused &&
                         model.pendingSend == nil && model.queuedTurns == [next] && service.startCalls == 0,
                         "confirmation retires the old request and preserves the explicit user pause")
            precondition(model.buffer.messages.contains { $0.id == "request" } &&
                         model.buffer.messages.contains { $0.id == "answer" })
            service.failStart = false
            service.completeEachSubmission = true
            model.setQueueAutomaticDispatchPaused(false)
            try await eventually { service.startCalls == 1 }
            precondition(service.sent.map { $0.0 } == [next.text] &&
                         service.receivedKeys == [next.submissionKey],
                         "the same session submits only the next request after explicit resume")
            model.disconnect()
        }

        do {
            let scope = "receipt-session"
            let files = LocalDataFileStore(instanceID: scope, accountScope: "account",
                sessionID: "test", rootDirectory: root)
            let store = ChatDraftStore(instanceID: scope, accountScope: "account",
                sessionID: "test", fileStore: files)
            let service = PendingRecoveryService()
            service.carriesRunSubmissionIdentity = true
            service.separatesRunAndHistory = true
            service.failStart = false
            service.completeEachSubmission = true
            service.echoesAdmissionSession = false
            service.holdNextProbe = true
            service.probeResults = [.alive]
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await model.load()
            model.draft = "first request"
            precondition(model.admitMessage())
            try await eventually { service.pendingProbe != nil }
            precondition(model.streamID == nil && model.activeTurnRecovery?.runID == "run-1")

            model.draft = "second request"
            precondition(model.admitMessage() && model.queuedTurns.first?.automaticAfterStreamID == nil &&
                         service.startCalls == 1, "the second request is durable while the first receipt is verified")
            service.pendingProbe?.resume(returning: .alive)
            service.pendingProbe = nil
            try await eventually { service.startCalls == 2 && model.completedReplies == 2 }
            precondition(service.sent.map { $0.0 } == ["first request", "second request"] &&
                         model.queuedTurns.isEmpty,
                         "a completed exact Run advances a queued follower that has no cached stream ID")
            model.disconnect()
        }
        print("RECOVERED_QUEUE_HANDOFF_PASS legacy confirmation and exact receipt continuation")
    }

    @MainActor static func pendingRecoveryTests() async throws {
        // A failed POST must not lose the durable snapshot during a second
        // atomic write. Linux Foundation's replaceItemAt used to unlink it.
        let probeRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("hermes-atomic-probe-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: probeRoot) }
        let probe = LocalDataFileStore(instanceID: "probe", accountScope: "account",
                                       sessionID: "session", rootDirectory: probeRoot)
        let first = Data("first-pending".utf8)
        let second = Data("replaced-pending".utf8)
        precondition(probe.savePending(first).succeeded)
        precondition(probe.loadPending().value == first)
        precondition(probe.savePending(second).succeeded)
        precondition(probe.loadPending().value == second,
                     "repeat pending writes must remain durable and readable")
        print("LOCAL_STORE_REPLACE_PASS")

        // Force the post-replacement read-back to fail. The previous committed
        // envelope must be restored, not deleted together with the new value.
        let rollbackRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("hermes-atomic-rollback-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: rollbackRoot) }
        let readBackCounter = AtomicReadBackCounter()
        let rollbackStore = LocalDataFileStore(
            instanceID: "rollback", accountScope: "account", sessionID: "session",
            rootDirectory: rollbackRoot,
            destinationReadBackVerifier: { url, _ in
                !url.lastPathComponent.hasPrefix("pending-") || readBackCounter.next() != 2
            })
        precondition(rollbackStore.savePending(first).succeeded)
        precondition(rollbackStore.savePending(second).failure
            == LocalStoreWriteFailure.diskWrite)
        precondition(rollbackStore.loadPending().value == first,
                     "failed post-replacement read-back must roll back the old durable value")
        print("LOCAL_STORE_ROLLBACK_PASS")

        // Cold-process recovery must restore a cursor AND its matching
        // accumulator, then attach the same Run without creating another POST.
        let checkpointFiles = LocalDataFileStore(instanceID: "checkpoint", accountScope: "account",
            sessionID: "test", rootDirectory: probeRoot)
        let checkpointStore = ChatDraftStore(instanceID: "checkpoint", accountScope: "account",
            sessionID: "test", fileStore: checkpointFiles)
        let checkpointReceipt = ActiveTurnRecovery(runID: "checkpoint-run", historyEnd: 0,
            knownIDs: [], text: "accepted question", attachmentPaths: [])
        var checkpointProjection = ChatTranscript()
        checkpointProjection.messages = [ChatMessage(id: "local-user", role: "user",
            content: checkpointReceipt.text, delivery: .accepted)]
        try checkpointProjection.apply(SSEFrame(event: "token", data: #"{"text":"partial answer"}"#, id: "cursor-1"))
        let checkpoint = RunRecoveryCheckpoint(version: 1, scope: "checkpoint|account",
            sessionID: "test", receipt: checkpointReceipt, historyEnd: 0, olderOffset: 0,
            cursor: "cursor-1", projection: checkpointProjection, approvals: [], clarifies: [])
        precondition(!checkpointProjection.exceedsCheckpointPayloadBudget(LocalDataFileStore.maxCheckpointBytes))
        var oversizedProjection = checkpointProjection
        oversizedProjection.reasoning = String(repeating: "a", count: LocalDataFileStore.maxCheckpointBytes + 1)
        precondition(oversizedProjection.exceedsCheckpointPayloadBudget(LocalDataFileStore.maxCheckpointBytes))
        let checkpointData = try JSONEncoder().encode(checkpoint)
        let checkpointReceiptData = try JSONEncoder().encode(checkpointReceipt)
        precondition(checkpointStore.saveActiveRun(checkpointReceiptData).succeeded)
        precondition(checkpointStore.saveCheckpoint(checkpointData).succeeded)
        precondition(checkpointStore.saveCheckpoint(Data(repeating: 1,
            count: LocalDataFileStore.maxCheckpointBytes + 1)).failure == .payloadTooLarge)
        precondition(checkpointStore.loadCheckpoint().value == checkpointData,
            "an oversized update cannot destroy the previous complete replay point")
        let checkpointService = PendingRecoveryService()
        checkpointService.rows = [["id": "canonical-user", "role": "user", "content": checkpointReceipt.text]]
        checkpointService.active = checkpointReceipt.runID
        let checkpointModel = NativeChatModel(sessionID: "test", api: checkpointService,
            draftStore: checkpointStore, displayScope: "checkpoint|account")
        await checkpointModel.load()
        try await eventually { !checkpointService.streamCursors.isEmpty }
        precondition(checkpointService.streamCursors == ["cursor-1"] && checkpointService.startCalls == 0)
        precondition(checkpointModel.buffer.messages.map(\.id).first == "canonical-user")
        precondition(checkpointModel.buffer.messages.last?.content == "partial answer")
        precondition(!checkpointModel.canSend)
        // Replayed event is ignored; a fresh event extends exactly one bubble.
        try checkpointModel.buffer.apply(SSEFrame(event: "token", data: #"{"text":"partial answer"}"#, id: "cursor-1"))
        try checkpointModel.buffer.apply(SSEFrame(event: "token", data: #"{"text":" continued"}"#, id: "cursor-2"))
        precondition(checkpointModel.buffer.messages.last?.content == "partial answer continued")
        checkpointModel.lastEventID = "cursor-2"
        checkpointModel.recoveryCheckpointRead = false
        let currentSnapshot = try await checkpointService.history(sessionID: "test", before: nil)
        checkpointModel.restoreRecoveryCheckpoint(from: currentSnapshot)
        precondition(checkpointModel.lastEventID == "cursor-2" &&
            checkpointModel.buffer.messages.last?.content == "partial answer continued",
            "disk restore must not regress a live in-memory cursor")
        precondition(checkpoint.resumeProjection(scope: "other|account", sessionID: "test",
            receipt: checkpointReceipt, snapshot: currentSnapshot) == nil)
        precondition(checkpoint.resumeProjection(scope: "checkpoint|account", sessionID: "test",
            receipt: ActiveTurnRecovery(runID: "other-run", historyEnd: 0, knownIDs: [],
                text: checkpointReceipt.text, attachmentPaths: []), snapshot: currentSnapshot) == nil)
        // Routine encoding commits a complete immutable projection. A forced
        // boundary then takes precedence over an older queued routine encode.
        checkpointModel.persistRecoveryCheckpoint()
        try await eventually {
            guard let data = checkpointStore.loadCheckpoint().value,
                  let saved = try? JSONDecoder().decode(RunRecoveryCheckpoint.self, from: data) else { return false }
            return saved.cursor == "cursor-2"
        }
        checkpointModel.lastCheckpointWrite = -.infinity
        checkpointModel.persistRecoveryCheckpoint()
        try checkpointModel.buffer.apply(SSEFrame(event: "token", data: #"{"text":" final"}"#, id: "cursor-3"))
        checkpointModel.lastEventID = "cursor-3"
        checkpointModel.persistRecoveryCheckpoint(force: true)
        guard let forcedData = checkpointStore.loadCheckpoint().value else {
            preconditionFailure("forced checkpoint missing")
        }
        let forced = try JSONDecoder().decode(RunRecoveryCheckpoint.self, from: forcedData)
        precondition(forced.cursor == "cursor-3" && forced.projection.canResume(at: "cursor-3"))
        await Task.yield()
        precondition(checkpointStore.loadCheckpoint().value == forcedData,
                     "an older asynchronous projection cannot overwrite a forced checkpoint")
        checkpointModel.disconnect()
        print("CHECKPOINT_PASS atomic scoped cold resume, replay deduplication, oversized fallback, live cursor and encoder fences")

        let attachment = ChatAttachmentPayload(name: "scan.pdf", path: "/attachments/new.pdf",
                                             mime: "application/pdf", size: 48, isImage: false)
        // A direct POST survives process loss with attachment refs and no automatic replay.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = LocalDataFileStore(instanceID: "test", accountScope: "account", sessionID: "test", rootDirectory: root)
        let durable = ChatDraftStore(instanceID: "test", accountScope: "account", sessionID: "test", fileStore: files)
        let originalService = PendingRecoveryService()
        let original = NativeChatModel(sessionID: "test", api: originalService, draftStore: durable)
        await original.load()
        original.draft = "durable"
        await original.send(attachments: [attachment])
        precondition(durable.loadPending().value != nil)
        original.disconnect()
        let restoredService = PendingRecoveryService()
        let restored = NativeChatModel(sessionID: "test", api: restoredService, draftStore: durable)
        precondition(restored.hasPendingSend && !restored.canSend)
        precondition(restored.pendingSend?.attachments == [attachment])
        precondition(restoredService.startCalls == 0)
        let restoredResult = await restored.reconcilePending()
        precondition(restoredResult == .absent && restoredService.startCalls == 0)
        restoredService.rows.append(["id": "delivered", "role": "user", "content": "durable",
            "attachments": [["path": attachment.path]]])
        let resolvedResult = await restored.reconcilePending()
        precondition(resolvedResult == .delivered && durable.loadPending().value == nil)
        restored.disconnect()
        print("PENDING_PASS durable direct POST survives restart and resolves without replay")

        // Keyed admission can be accepted before a user row is written.
        // A lost response plus empty history is not authority to retry.
        do {
            let keyedRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: keyedRoot) }
            let keyedFiles = LocalDataFileStore(instanceID: "keyed", accountScope: "account",
                sessionID: "test", rootDirectory: keyedRoot)
            let keyedStore = ChatDraftStore(instanceID: "keyed", accountScope: "account",
                sessionID: "test", fileStore: keyedFiles)
            let service = PendingRecoveryService()
            service.carriesRunSubmissionIdentity = true
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: keyedStore)
            await model.load()
            service.beforeStart = {
                let stored = try! JSONDecoder().decode(NativeChatModel.PendingSend.self,
                    from: keyedStore.loadPending().value!)
                precondition(stored.submissionKey == service.receivedKeys.last! &&
                             RunSubmissionIdentity.valid(stored.submissionKey!),
                             "the same key must be on disk before network transport")
            }
            model.draft = "keyed submission"
            _ = await model.send()
            // The fixture carries a key but does not advertise durable idempotency.
            // A lost response must not trigger a second original POST.
            precondition(service.startCalls == 1 && model.pendingSend?.submissionKey != nil)
            let key = model.pendingSend?.submissionKey
            model.disconnect()
            service.beforeStart = nil
            let restored = NativeChatModel(sessionID: "test", api: service, draftStore: keyedStore)
            precondition(restored.pendingSend?.submissionKey == key)
            let missing = await restored.reconcilePending()
            precondition(missing == .failed && !restored.canSend && !restored.canResendPending &&
                          service.startCalls == 1,
                          "missing history cannot authorize replay of a keyed admission")
            let retried = await restored.resendPending()
            precondition(!retried && service.startCalls == 1)
            restored.disconnect()
        }
        print("PENDING_PASS durable submission key before transport, restart, no replay on absence")

        // Targeted failure injection at both sides of the admission boundary.
        // Reject the protected file read-back, not the whole storage root.
        for failingPrefix in ["pending-", "active-run-"] {
            let faultRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: faultRoot) }
            let faultFiles = LocalDataFileStore(instanceID: "keyed-fault", accountScope: "account",
                sessionID: "test", rootDirectory: faultRoot,
                destinationReadBackVerifier: { url, data in
                    !url.lastPathComponent.hasPrefix(failingPrefix) &&
                        (try? Data(contentsOf: url)) == data
                })
            let faultStore = ChatDraftStore(instanceID: "keyed-fault", accountScope: "account",
                sessionID: "test", fileStore: faultFiles)
            let service = PendingRecoveryService()
            service.carriesRunSubmissionIdentity = true
            service.failStart = false
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: faultStore)
            await model.load()
            model.draft = "keep this draft"
            _ = await model.send()
            if failingPrefix == "pending-" {
                precondition(service.startCalls == 0 && model.pendingSend != nil &&
                             model.draft == "keep this draft" && !model.canSend,
                             "failed pre-POST commit cannot send")
            } else {
                precondition(service.startCalls == 1 && faultStore.loadPending().value != nil &&
                             model.activeTurnRecovery == nil && !model.canSend,
                             "failed post-acceptance receipt must preserve the original pending proof")
                let saved = try JSONDecoder().decode(NativeChatModel.PendingSend.self,
                    from: faultStore.loadPending().value!)
                precondition(saved.submissionKey == service.receivedKeys.last!)
                model.disconnect()
                let reopened = NativeChatModel(sessionID: "test", api: service, draftStore: faultStore)
                precondition(reopened.pendingSend?.submissionKey == saved.submissionKey && !reopened.canSend)
                precondition(service.startCalls == 1)
                reopened.disconnect()
            }
            model.disconnect()
        }
        print("PENDING_PASS pre-POST write and post-acceptance receipt fault injection")

        // Fail queue retirement after the accepted Run has committed.
        // The original durable queue and pending identities must survive.
        do {
            let queueRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: queueRoot) }
            let writes = AtomicReadBackCounter()
            let queueFiles = LocalDataFileStore(instanceID: "queue-fault", accountScope: "account",
                sessionID: "test", rootDirectory: queueRoot,
                destinationReadBackVerifier: { url, data in
                    // The queue writes are: seed two waiting rows, reserve
                    // the first, publish `.submitting`, then retire it after
                    // the accepted receipt is durable. Only that fourth write
                    // fails. Do not reject `.submitting`: its recovery retry
                    // must still be able to commit the same durable boundary.
                    if url.lastPathComponent.hasPrefix("queue-"), writes.next() >= 4 {
                        return false
                    }
                    return (try? Data(contentsOf: url)) == data
                })
            let queueStore = ChatDraftStore(instanceID: "queue-fault", accountScope: "account",
                sessionID: "test", fileStore: queueFiles)
            let service = PendingRecoveryService()
            service.carriesRunSubmissionIdentity = true
            service.failStart = false
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: queueStore)
            await model.load()
            // Keep a sibling so retirement requires an atomic replacement
            // instead of a deletion, which uses a different storage path.
            model.setQueuedTurns([
                ChatQueuedTurn(id: "first", text: "first", attachments: [], composerText: "first",
                    origin: .userInput, automaticAfterStreamID: nil, admittedAt: 1),
                ChatQueuedTurn(id: "sibling", text: "sibling", attachments: [], composerText: "sibling",
                    origin: .userInput, automaticAfterStreamID: nil, admittedAt: 2)
            ])
            _ = await model.flushQueuedIfNeeded()
            precondition(service.startCalls == 1, "queue retirement fault sends exactly once")
            precondition(model.queuedTurns.count == 2,
                         "failed queue retirement preserves both durable rows")
            precondition(model.pendingSend != nil,
                         "failed queue retirement preserves the pre-POST pending proof")
            precondition(model.activeTurnRecovery != nil,
                         "failed queue retirement preserves the accepted Run receipt")
            precondition(model.queueAutomaticDispatchPaused,
                         "failed queue retirement pauses automatic dispatch")
            precondition(writes.count() == 4,
                         "accepted receipt has exactly one settlement write attempt")
            let durableQueue = ChatSendQueueCodec.decode(queueStore.loadQueuedResult().value!)!
            let pending = try JSONDecoder().decode(NativeChatModel.PendingSend.self, from: queueStore.loadPending().value!)
            let receipt = try JSONDecoder().decode(ActiveTurnRecovery.self, from: queueStore.loadActiveRun().value!)
            precondition(durableQueue.first?.submissionKey == pending.submissionKey &&
                         receipt.submissionKey == pending.submissionKey)
            model.disconnect()
            let repairedFiles = LocalDataFileStore(instanceID: "queue-fault", accountScope: "account",
                sessionID: "test", rootDirectory: queueRoot)
            let repairedStore = ChatDraftStore(instanceID: "queue-fault", accountScope: "account",
                sessionID: "test", fileStore: repairedFiles)
            let restored = NativeChatModel(sessionID: "test", api: service, draftStore: repairedStore)
            await restored.load()
            precondition(restored.queuedTurns.map(\.id) == ["sibling"] &&
                         restored.pendingSend == nil && service.startCalls == 1,
                         "relaunch retires only the original accepted row, without sending the sibling")
            restored.disconnect()
        }
        print("PENDING_PASS queue retirement fault and restart settlement without replay")
        // Corrupt pending data must not become sendable after a successful history GET.
        _ = durable.savePending(Data("invalid pending".utf8))
        let corruptService = PendingRecoveryService()
        let corrupt = NativeChatModel(sessionID: "test", api: corruptService, draftStore: durable)
        await corrupt.load()
        precondition(corrupt.pendingRecoveryUnreadable &&
                     corrupt.messageOutbox.attachmentOwnershipUnverified &&
                     corrupt.outboxStorageHealth == .ok && !corrupt.canSend)
        precondition(!corrupt.validateLocalData().succeeded)
        precondition(!corrupt.retryQueuePersistence().succeeded)
        corrupt.abandonUnreadablePending()
        precondition(!corrupt.pendingRecoveryUnreadable && corrupt.pendingSend == nil &&
                     !corrupt.messageOutbox.attachmentOwnershipUnverified &&
                     corrupt.outboxStorageHealth == .ok &&
                     !corrupt.canSend && corrupt.canAcceptMessage &&
                     corruptService.startCalls == 0,
                     "abandoning corrupt proof never authorizes replay before a fresh sync")
        precondition(durable.loadPending().value == nil)
        await corrupt.load()
        precondition(!corrupt.pendingRecoveryUnreadable && corrupt.pendingSend == nil &&
                     corrupt.canSend && corruptService.startCalls == 0,
                     "a fresh authoritative sync may unlock new delivery after explicit abandonment")
        corrupt.disconnect()
        // An identical OLD user message is never proof that THIS POST arrived.
        let oldService = PendingRecoveryService()
        let retrySuite = "HermesLegacyRetry-" + UUID().uuidString
        let retryDefaults = UserDefaults(suiteName: retrySuite)!
        defer { retryDefaults.removePersistentDomain(forName: retrySuite) }
        let retryRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: retryRoot) }
        let retryStore = ChatDraftStore(instanceID: "legacy-retry", accountScope: "account", sessionID: "test",
            defaults: retryDefaults, fileStore: LocalDataFileStore(instanceID: "legacy-retry", accountScope: "account",
                sessionID: "test", rootDirectory: retryRoot))
        let old = NativeChatModel(sessionID: "test", api: oldService, draftStore: retryStore)
        await old.load()
        old.draft = "same"
        await old.send(attachments: [attachment])
        precondition(old.transcript.messages.last?.attachmentPaths == [attachment.path])
        old.draft = "new draft"
        let absent = await old.reconcilePending()
        precondition(absent == .absent && old.canResendPending && !old.canSend)
        precondition(old.transcript.messages.filter { $0.delivery == .unconfirmed }.count == 1)
        precondition(old.draft == "new draft" && oldService.startCalls == 1)
        oldService.failStart = false
        let oldPendingID = old.pendingSend!.id
        oldService.beforeStart = {
            let queued = ChatSendQueueCodec.decode(retryStore.loadQueuedResult().value!)!.first!
            let pending = try! JSONDecoder().decode(NativeChatModel.PendingSend.self,
                from: retryStore.loadPending().value!)
            precondition(queued.id == "legacy-retry-" + oldPendingID && queued.delivery == .submitting &&
                         queued.admission.isAdmitted &&
                         queued.submittedAt.map({ abs($0 - pending.createdAt) <= 0.000_001 }) == true &&
                         queued.submissionKey == pending.submissionKey &&
                         pending.queuedTurnID == queued.id && pending.id == queued.localMessageID &&
                         queued.attachments == [attachment], "legacy retry uses durable Outbox before network mutation")
        }
        let resent = await old.resendPending()
        precondition(resent && oldService.startCalls == 2)
        precondition(oldService.sent.last?.0 == "same" && oldService.sent.last?.1 == [attachment])
        precondition(old.draft == "new draft" && old.settledAttachmentPaths == [attachment.path])
        old.disconnect()
        print("PENDING_PASS old identical text excluded; explicit retry preserves newer draft and original attachments")

        // Accepted POST, lost response, then a GET with the canonical new row.
        let acceptedService = PendingRecoveryService()
        let accepted = NativeChatModel(sessionID: "test", api: acceptedService)
        await accepted.load()
        accepted.draft = "same"
        await accepted.send(attachments: [attachment])
        acceptedService.rows.append(["id": "new", "role": "user", "content": "same",
                                    "attachments": [["path": attachment.path]]])
        let delivered = await accepted.reconcilePending()
        precondition(delivered == .delivered && acceptedService.startCalls == 1)
        precondition(accepted.transcript.messages.map(\.id) == ["old", "new"])
        precondition(accepted.canSend && !accepted.canResendPending && accepted.draft.isEmpty)
        precondition(accepted.settledAttachmentPaths == [attachment.path])
        accepted.disconnect()
        print("PENDING_PASS lost response reconciles new authoritative row with no POST replay or duplicate bubble")

        // build224: the accepted user row is hidden behind >145 tool rows.
        let deepService = PendingRecoveryService()
        deepService.historyPageLimit = 60
        let deep = NativeChatModel(sessionID: "test", api: deepService)
        await deep.load()
        deep.draft = "deep message"
        await deep.send()
        deepService.rows.append(["id": "deep-user", "role": "user",
                                 "content": "deep message"])
        deepService.rows += (0..<145).map { n in
            ["id": "deep-tool-\(n)", "role": "tool", "content": "done",
             "tool_call_id": "deep-tool-\(n)"]
        }
        deepService.rows.append(["id": "deep-reply", "role": "assistant",
                                 "content": "finished"])
        let deepResult = await deep.reconcilePending()
        precondition(deepResult == .delivered && deepService.historyPageCalls >= 2
                     && deepService.startCalls == 1 && deep.pendingSend == nil,
                     "long pending send needs contiguous read-only pages, never replay")
        deep.disconnect()
        print("PENDING_PASS pending message confirmed across 145 tool rows")

        let hiddenRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("HermesHiddenPending-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: hiddenRoot) }
        let hiddenStore = ChatDraftStore(instanceID: "hidden", accountScope: "account",
            sessionID: "test", fileStore: LocalDataFileStore(
                instanceID: "hidden", accountScope: "account",
                sessionID: "test", rootDirectory: hiddenRoot))
        let hiddenService = PendingRecoveryService()
        let hidden = NativeChatModel(sessionID: "test", api: hiddenService,
                                     draftStore: hiddenStore)
        await hidden.load()
        hidden.draft = "hidden unresolved"
        await hidden.send()
        hidden.discardPending()
        precondition(hidden.pendingSend?.hiddenFromTranscript == true
                     && hidden.uncertain && !hidden.canSend
                     && hiddenService.startCalls == 1,
                     "discard must preserve unverified delivery evidence; " +
                     "hidden=\(hidden.pendingSend?.hiddenFromTranscript == true) " +
                     "disposition=\(hidden.submissionDisposition.label) " +
                     "uncertain=\(hidden.uncertain) canSend=\(hidden.canSend) " +
                     "startCalls=\(hiddenService.startCalls)")
        hidden.disconnect()
        let hiddenRestart = NativeChatModel(sessionID: "test",
            api: PendingRecoveryService(), draftStore: hiddenStore)
        precondition(hiddenRestart.pendingSend?.hiddenFromTranscript == true
                     && hiddenRestart.buffer.messages.isEmpty && !hiddenRestart.canSend,
                     "cold restart preserves the hidden disposition and send lock")
        await hiddenRestart.refresh()
        precondition(hiddenRestart.pendingSend == nil && !hiddenRestart.uncertain,
                     "verified absence retires hidden record without resending")
        hiddenRestart.disconnect()

        // Two new identical user rows after the POST boundary may come from
        // concurrent clients. No receipt exists to attribute either one.
        let collidingService = PendingRecoveryService()
        let colliding = NativeChatModel(sessionID: "test", api: collidingService)
        await colliding.load()
        colliding.draft = "same"
        await colliding.send()
        collidingService.rows.append(["id": "other-client", "role": "user", "content": "same"])
        collidingService.rows.append(["id": "possible-echo", "role": "user", "content": "same"])
        let ambiguous = await colliding.reconcilePending()
        precondition(ambiguous == .failed && colliding.uncertain && !colliding.canSend,
                     "multiple identical new rows cannot prove which POST was accepted")
        colliding.disconnect()

        // Same attachment-only text is insufficient if the actual file differs.
        for mode in ["missing-ref", "active", "truncated", "history-failed", "read-only", "changed-history"] {
            let service = PendingRecoveryService()
            let model = NativeChatModel(sessionID: "test", api: service)
            await model.load()
            await model.send(attachments: [attachment])
            switch mode {
            case "missing-ref":
                service.rows.append(["id": "new", "role": "user", "content": "（仅附件）",
                                     "attachments": [["path": "/attachments/different.pdf"]]])
            case "active": service.active = "still-working"
            case "truncated": service.offset = 40
            case "history-failed": service.failHistory = true
            case "read-only": service.readOnly = true
            default: service.rows = []
            }
            let result = await model.reconcilePending()
            precondition(result == .failed && model.uncertain && !model.canSend && !model.canResendPending, mode)
            precondition(model.transcript.messages.contains { $0.delivery == .unconfirmed }, mode)
            let retry = await model.resendPending()
            precondition(!retry && service.startCalls == 1 && model.settledAttachmentPaths.isEmpty, mode)
            model.disconnect()
        }
        print("PENDING_PASS ambiguous attachment, active run, partial/changed history and failed GET keep retry locked")

        // A silent foreground refresh must retain the pending bubble, too.
        let foregroundService = PendingRecoveryService()
        let foreground = NativeChatModel(sessionID: "test", api: foregroundService)
        await foreground.load()
        foreground.draft = "same"
        await foreground.send()
        foreground.disconnect()
        await foreground.resumeForeground()
        precondition(foreground.canResendPending && !foreground.canSend)
        precondition(foreground.transcript.messages.last?.delivery == .unconfirmed)
        foreground.discardPending()
        precondition(foreground.canSend && foreground.draft == "same")
        foreground.disconnect()
        print("PENDING_PASS foreground resume retains pending controls; explicit discard preserves original draft")

        // Accepted POST -> durable active-run receipt -> cold restart -> GET
        // reconciliation; no extra POST and no premature queue release.
        do {
            let activeRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("Hermes166-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: activeRoot) }
            let activeFiles = LocalDataFileStore(
                instanceID: "accepted", accountScope: "account",
                sessionID: "test", rootDirectory: activeRoot)
            let activeStore = ChatDraftStore(
                instanceID: "accepted", accountScope: "account",
                sessionID: "test", fileStore: activeFiles)
            let service = PendingRecoveryService()
            service.failStart = false
            let model = NativeChatModel(sessionID: "test", api: service,
                                        draftStore: activeStore)
            await model.load()
            model.draft = "accepted with attachment"
            let submitted = await model.send(attachments: [attachment])
            precondition(submitted && service.startCalls == 1)
            precondition(activeStore.loadActiveRun().value != nil,
                         "accepted run must persist separately from PendingSend")
            guard let acceptedBytes = activeStore.loadActiveRun().value else {
                preconditionFailure("accepted run receipt is missing")
            }
            let acceptedReceipt = try JSONDecoder().decode(ActiveTurnRecovery.self, from: acceptedBytes)
            precondition(acceptedReceipt.historyEnd != nil,
                         "accepted receipt must retain the pre-POST history boundary")
            precondition(activeStore.loadPending().value == nil,
                         "a stored accepted run allows clearing pre-POST pending data")
            model.disconnect()

            let recoveryService = PendingRecoveryService()
            recoveryService.active = "accepted"
            let resumed = NativeChatModel(sessionID: "test", api: recoveryService,
                                          draftStore: activeStore)
            precondition(resumed.activeTurnRecovery?.runID == "accepted")
            precondition(!resumed.canSend && recoveryService.startCalls == 0)
            await resumed.load()
            precondition(resumed.running && !resumed.canSend,
                         "relaunch must reconnect to known active run without POST")
            recoveryService.active = nil
            await resumed.refresh()
            precondition(resumed.activeTurnRecovery != nil && !resumed.canSend,
                         "missing active stream with no reply is still inconclusive")
            precondition(resumed.notice?.contains("无法确认") == true,
                         "history GET must retain unresolved accepted-run explanation")
            recoveryService.rows.append([
                "id": "fresh", "role": "user", "content": "accepted with attachment",
                "attachments": [["path": attachment.path]]
            ])
            recoveryService.rows.append([
                "id": "fresh-answer", "role": "assistant", "content": "completed"
            ])
            await resumed.refresh()
            precondition(resumed.activeTurnRecovery == nil
                         && activeStore.loadActiveRun().value == nil,
                         "verified reply should retire accepted-run receipt on disk")
            precondition(resumed.canSend && recoveryService.startCalls == 0,
                         "safe recovery must never replay the original POST")
            resumed.disconnect()
            print("PENDING_PASS accepted-run receipt survives restart, locks ambiguity and resolves without replay")

            _ = activeStore.saveActiveRun(Data("invalid accepted receipt".utf8))
            let damaged = NativeChatModel(sessionID: "test", api: PendingRecoveryService(),
                                          draftStore: activeStore)
            await damaged.load()
            precondition(damaged.activeRecoveryUnreadable && !damaged.canSend,
                         "corrupt accepted-run storage must fail closed")
            damaged.abandonUnreadableActiveRecovery()
            await damaged.refresh()
            precondition(!damaged.activeRecoveryUnreadable && damaged.canSend,
                         "explicit discard plus GET may unlock a corrupt local record")
            damaged.disconnect()
        }

        // Receipt exists, but the history snapshot temporarily omits
        // active_stream_id. A bounded run-status probe may attach only when the
        // exact run is alive; unknown status never unlocks a POST.
        for result in [ActiveRunProbe.alive, .terminal(.completed),
                       .terminal(.failed), .terminal(.cancelled),
                       .terminal(.interrupted), .unknown] {
            do {
                let probeRoot = FileManager.default.temporaryDirectory
                    .appendingPathComponent("HermesRunProbe-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: probeRoot) }
                let probeFiles = LocalDataFileStore(
                    instanceID: "probe", accountScope: "account",
                    sessionID: "test", rootDirectory: probeRoot)
                let probeStore = ChatDraftStore(
                    instanceID: "probe", accountScope: "account",
                    sessionID: "test", fileStore: probeFiles)
                let receipt = ActiveTurnRecovery(
                    runID: "receipt-run", historyEnd: 0, knownIDs: [],
                    text: "receipt text", attachmentPaths: [])
                let data = try JSONEncoder().encode(receipt)
                precondition(probeStore.saveActiveRun(data).succeeded)
                let service = PendingRecoveryService()
                service.probeResults = [result]
                if result == .terminal(.completed) {
                    service.rowsAfterProbe = [
                        ["id": "sent", "role": "user", "content": "receipt text"],
                        ["id": "reply", "role": "assistant", "content": "final"]
                    ]
                }
                let model = NativeChatModel(
                    sessionID: "test", api: service, draftStore: probeStore)
                await model.load()
                try await eventually { service.probeCalls == 1 }
                if result == .alive {
                    try await eventually { model.streamID == receipt.runID }
                    precondition(!model.canSend && model.uncertain == false,
                                 "a proven live receipt attaches without replaying the POST")
                } else if case .terminal(let outcome) = result {
                    try await eventually { model.activeTurnRecovery == nil }
                    precondition(!model.uncertain && model.canSend && model.streamID == nil
                                 && model.queueAutomaticDispatchPaused && probeStore.loadActiveRun().value == nil,
                                 "verified terminal run syncs history without replaying the POST")
                    precondition(model.notice == outcome.notice,
                                 "distinct terminal results retain their user-visible outcome")
                } else {
                    precondition(model.uncertain && !model.canSend
                                 && model.streamID == nil && probeStore.loadActiveRun().value != nil,
                                 "unknown status remains locked until history proves completion")
                }
                precondition(service.startCalls == 0,
                             "run-status probing must never replay the original POST")
                model.disconnect()
            }
        }
        print("PENDING_PASS receipt-only run probe attaches alive and fails closed otherwise")

        // A checkpoint is a display/resume hint, never the terminal authority.
        // Preserve the exact accepted reply through the production settlement
        // transaction even when that optional hint cannot be used.
        enum CheckpointFixture {
            case unreadableEnvelope
            case invalidPayload
            case wrongScope
            case wrongSession
        }
        for fixture in [CheckpointFixture.unreadableEnvelope, .invalidPayload,
                        .wrongScope, .wrongSession] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let instanceID = "terminal-checkpoint-\(String(describing: fixture))"
            let files = LocalDataFileStore(instanceID: instanceID, accountScope: "account",
                sessionID: "test", rootDirectory: root)
            let store = ChatDraftStore(instanceID: instanceID, accountScope: "account",
                sessionID: "test", fileStore: files)
            let receipt = ActiveTurnRecovery(runID: "terminal-with-checkpoint", historyEnd: 1,
                knownIDs: ["old"], text: "accepted terminal prompt", attachmentPaths: [],
                terminalStatus: .completed, pendingSendID: "terminal-checkpoint-pending")
            let receiptData = try JSONEncoder().encode(receipt)
            precondition(store.saveActiveRun(receiptData).succeeded)
            var projection = ChatTranscript()
            projection.messages = [ChatMessage(id: receipt.pendingSendID!, role: "user",
                content: receipt.text, delivery: .accepted)]
            let checkpoint = RunRecoveryCheckpoint(version: 1, scope: instanceID + "|account",
                sessionID: "test", receipt: receipt, historyEnd: 1, olderOffset: 0,
                cursor: "", projection: projection, approvals: [], clarifies: [])
            switch fixture {
            case .unreadableEnvelope:
                try Data("invalid protected checkpoint envelope".utf8).write(to: files.checkpointURL)
            case .invalidPayload:
                precondition(store.saveCheckpoint(Data("invalid checkpoint payload".utf8)).succeeded)
            case .wrongScope:
                let other = RunRecoveryCheckpoint(version: 1,
                    scope: "another-instance|account", sessionID: checkpoint.sessionID,
                    receipt: checkpoint.receipt, historyEnd: checkpoint.historyEnd,
                    olderOffset: checkpoint.olderOffset, cursor: checkpoint.cursor,
                    projection: checkpoint.projection, approvals: checkpoint.approvals,
                    clarifies: checkpoint.clarifies)
                let encodedOther = try JSONEncoder().encode(other)
                precondition(store.saveCheckpoint(encodedOther).succeeded)
            case .wrongSession:
                let other = RunRecoveryCheckpoint(version: 1, scope: checkpoint.scope,
                    sessionID: "another-session", receipt: checkpoint.receipt,
                    historyEnd: checkpoint.historyEnd, olderOffset: checkpoint.olderOffset,
                    cursor: checkpoint.cursor, projection: checkpoint.projection,
                    approvals: checkpoint.approvals, clarifies: checkpoint.clarifies)
                let encodedOther = try JSONEncoder().encode(other)
                precondition(store.saveCheckpoint(encodedOther).succeeded)
            }
            let service = PendingRecoveryService()
            service.carriesRunSubmissionIdentity = true
            service.separatesRunAndHistory = true
            service.terminalReplyOutput = "protected terminal answer"
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: store,
                displayScope: instanceID + "|account")
            model.restoreAcceptedReceiptForTesting(receipt)
            model.streamID = receipt.runID
            model.observedRun.observe(.settled(runID: receipt.runID, outcome: .completed))
            precondition(model.finalizeArchivedRun(runID: receipt.runID, outcome: .completed),
                "a damaged or unrelated checkpoint cannot block exact terminal archiving")
            precondition(store.loadActiveRun().value == nil && store.loadCheckpoint().value == nil)
            let archives = store.loadRunArchives()
            precondition(archives.result.succeeded && archives.value.count == 1)
            let archive = try JSONDecoder().decode(RunReplyArchive.self, from: archives.value[0].payload)
            precondition(archive.receipt == receipt && archive.outcome == .completed &&
                archive.valid(scope: instanceID + "|account", sessionID: "test", runID: receipt.runID))
            precondition(archive.messages.contains { $0.content == service.terminalReplyOutput })
            precondition(archive.messages.filter { $0.role == "user" }.map(\.content) == [receipt.text])
            precondition(model.queueRecoveryPaused && model.retryQueuePersistence().succeeded &&
                !model.queueRecoveryPaused,
                "queue proof can release a normal terminal pause after the receipt retires")
            model.disconnect()
            let restored = NativeChatModel(sessionID: "test", api: service, draftStore: store,
                displayScope: instanceID + "|account")
            await restored.load()
            precondition(restored.activeTurnRecovery == nil &&
                restored.archivedRunReplies.map(\.runID) == [receipt.runID] &&
                service.probeCalls == 0 && service.startCalls == 0)
            restored.disconnect()
        }
        print("PENDING_PASS damaged or unrelated checkpoints cannot block protected terminal settlement")

        // A verified Gateway terminal must unlock the next actual POST even
        // while history is missing. Preserve the protected archive on restart.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let files = LocalDataFileStore(instanceID: "terminal-archive", accountScope: "account",
                sessionID: "test", rootDirectory: root)
            let store = ChatDraftStore(instanceID: "terminal-archive", accountScope: "account",
                sessionID: "test", fileStore: files)
            let receipt = ActiveTurnRecovery(runID: "old-terminal", historyEnd: 1,
                knownIDs: ["old"], text: "first prompt", attachmentPaths: [],
                terminalStatus: .completed)
            let encodedTerminalReceipt = try JSONEncoder().encode(receipt)
            precondition(store.saveActiveRun(encodedTerminalReceipt).succeeded)
            let service = PendingRecoveryService()
            service.carriesRunSubmissionIdentity = true
            service.failStart = false
            service.terminalReplyOutput = "terminal output before history"
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await model.load()
            try await eventually { model.activeTurnRecovery == nil && model.canSend }
            precondition(store.loadRunArchives().value.map(\.runID) == ["old-terminal"])
            precondition(model.transcript.messages.contains { $0.content == "first prompt" })
            precondition(model.transcript.messages.contains { $0.content == "terminal output before history" })
            model.draft = "next message"
            let sentNext = await model.send()
            precondition(sentNext)
            precondition(service.startCalls == 1, "terminal handoff permits exactly one new POST")
            precondition(store.loadRunArchives().value.map(\.runID) == ["old-terminal"])
            model.disconnect()
            let restored = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            precondition(restored.transcript.messages.contains { $0.content == "first prompt" },
                         "old archived user remains visible across cold start")
            precondition(restored.transcript.messages.contains { $0.content == "terminal output before history" },
                         "terminal-only output survives a later submission and cold start")
            restored.disconnect()
        }

        // Exercise twenty actual sends with history unavailable after the
        // initial access check. Repeated identical prompts are different Runs.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let files = LocalDataFileStore(instanceID: "twenty-runs", accountScope: "account",
                sessionID: "test", rootDirectory: root)
            let store = ChatDraftStore(instanceID: "twenty-runs", accountScope: "account",
                sessionID: "test", fileStore: files)
            let service = PendingRecoveryService()
            service.carriesRunSubmissionIdentity = true
            service.separatesRunAndHistory = true
            service.failStart = false
            service.completeEachSubmission = true
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: store,
                displayScope: "twenty-runs|account")
            await model.load()
            service.failHistory = true
            for number in 1...20 {
                precondition(model.canSend, "prior terminal must not block next submission")
                model.draft = "same prompt"
                let sent = await model.send()
                precondition(sent)
                try await eventually { model.activeTurnRecovery == nil && model.canSend && model.completedReplies == UInt(number) }
                precondition(service.startCalls == number)
                precondition(store.loadRunArchives().value.count == number)
                precondition(model.transcript.messages.filter { $0.role == "assistant" && $0.content == "answer for run-\(number)" }.count == 1)
            }
            precondition(Set(service.receivedKeys.compactMap { $0 }).count == 20)
            precondition(model.transcript.messages.filter { $0.role == "user" && $0.content == "same prompt" }.count == 20)
            model.disconnect()
            let restored = NativeChatModel(sessionID: "test", api: service, draftStore: store,
                displayScope: "twenty-runs|account")
            precondition(restored.transcript.messages.filter { $0.role == "user" && $0.content == "same prompt" }.count == 20)
            for number in 1...20 {
                precondition(restored.transcript.messages.filter { $0.role == "assistant" && $0.content == "answer for run-\(number)" }.count == 1)
            }
            precondition(store.loadActiveRun().value == nil && service.startCalls == 20)
            restored.disconnect()
        }
        print("PENDING_PASS twenty distinct completed submissions with missing history and restart")

        // A slow message GET on a settled, already authorized Gateway
        // session must not take ownership of the next original POST.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let files = LocalDataFileStore(instanceID: "slow-history", accountScope: "account",
                sessionID: "test", rootDirectory: root)
            let store = ChatDraftStore(instanceID: "slow-history", accountScope: "account",
                sessionID: "test", fileStore: files)
            let service = PendingRecoveryService()
            service.separatesRunAndHistory = true
            service.carriesRunSubmissionIdentity = true
            service.failStart = false
            service.completeEachSubmission = true
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await model.load()
            model.draft = "first"
            let first = await model.send()
            precondition(first)
            try await eventually { model.activeTurnRecovery == nil && model.canSend }
            service.holdHistory = true
            let refresh = Task { await model.refresh(silent: true) }
            try await eventually { service.historyWait != nil }
            precondition(model.canSend && model.dispatchIdle && !model.uncertain,
                         "message-only I/O cannot disable an authorized settled composer")
            let requests = service.historyCalls
            await model.refresh(silent: true)
            precondition(service.historyCalls == requests, "only one content owner per revision")
            model.draft = "second"
            let second = await model.send()
            precondition(second && service.startCalls == 2)
            try await eventually { model.activeTurnRecovery == nil && model.canSend }
            service.holdHistory = false
            let stale = try ChatSnapshot(data: JSONSerialization.data(withJSONObject: [
                "session_id": "test", "messages": service.rows, "_messages_offset": 0
            ]))
            let waiting = service.historyWait
            service.historyWait = nil
            waiting?.resume(returning: stale)
            await refresh.value
            precondition(model.canSend && service.startCalls == 2)
            precondition(model.transcript.messages.contains { $0.content == "answer for run-2" },
                         "stale message GET must not overwrite the newer reply")
            precondition(store.loadRunArchives().value.count == 2)
            model.disconnect()
        }
        print("PENDING_PASS settled history request cannot lock or replace a new turn")

        // Independent status must survive a subsequent unavailable message
        // page. Admission stays local; no duplicate run is posted.
        for unavailable in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = ChatDraftStore(instanceID: "status-content", accountScope: "account",
                sessionID: "test", fileStore: LocalDataFileStore(instanceID: "status-content",
                    accountScope: "account", sessionID: "test", rootDirectory: root))
            let service = PendingRecoveryService()
            service.separatesRunAndHistory = true
            service.carriesRunSubmissionIdentity = true
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await model.load()
            service.active = unavailable ? nil : "still-running"
            service.statusUnknown = unavailable
            service.unavailableRunID = unavailable ? "expired" : nil
            service.failHistory = true
            await model.refresh(silent: true)
            if unavailable {
                precondition(model.observedRun == .unknown(runID: "expired"))
                precondition(model.unavailableRunStatusID == "expired")
            } else {
                precondition(model.observedRun == .active(runID: "still-running"))
            }
            precondition(!model.historyFresh && !model.canSend && model.canAcceptMessage)
            model.draft = "saved during history outage"
            let accepted = await model.acceptMessage()
            precondition(accepted && service.startCalls == 0)
            precondition(model.queuedTurns.contains { $0.text == "saved during history outage" })
            model.disconnect()
        }
        print("PENDING_PASS independent Run observations survive unavailable history")

        // A previously authorized idle session need not have a terminal Run
        // to separate its message GET from actual delivery.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let files = LocalDataFileStore(instanceID: "idle-content", accountScope: "account",
                sessionID: "test", rootDirectory: root)
            let store = ChatDraftStore(instanceID: "idle-content", accountScope: "account",
                sessionID: "test", fileStore: files)
            let service = PendingRecoveryService()
            service.separatesRunAndHistory = true
            service.carriesRunSubmissionIdentity = true
            service.failStart = false
            service.completeEachSubmission = true
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await model.load()
            precondition(model.canSend && service.startCalls == 0)
            service.failHistory = true
            await model.refresh(silent: true)
            precondition(model.canSend && !model.uncertain && !model.historyFresh,
                         "a failed content GET cannot invent an unknown execution")
            service.failHistory = false
            service.holdHistory = true
            let refresh = Task { await model.refresh(silent: true) }
            try await eventually { service.historyWait != nil }
            precondition(model.canSend && !model.uncertain)
            model.draft = "message during independent content read"
            let accepted = await model.acceptMessage()
            precondition(accepted && model.draft.isEmpty)
            try await eventually { service.startCalls == 1 && model.activeTurnRecovery == nil && model.canSend }
            service.holdHistory = false
            let waiting = service.historyWait
            service.historyWait = nil
            waiting?.resume(returning: try ChatSnapshot(data: JSONSerialization.data(withJSONObject: [
                "session_id": "test", "messages": service.rows, "_messages_offset": 0
            ])))
            await refresh.value
            precondition(service.startCalls == 1 && model.canSend &&
                model.transcript.messages.contains { $0.content == "answer for run-1" })
            model.disconnect()
        }
        print("PRODUCTION_OUTBOX_PASS idle content failure and stalled GET do not block actual delivery")

        // A never-submitted admission is not an ambiguous POST. Recover it
        // automatically on reconnect; user pause remains independently durable.
        for userPaused in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let files = LocalDataFileStore(instanceID: "admitted-restart", accountScope: "account",
                sessionID: "test", rootDirectory: root)
            let store = ChatDraftStore(instanceID: "admitted-restart", accountScope: "account",
                sessionID: "test", fileStore: files)
            let service = PendingRecoveryService()
            service.separatesRunAndHistory = true
            service.carriesRunSubmissionIdentity = true
            service.failStart = false
            service.completeEachSubmission = true
            let first = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await first.load()
            first.setQueueAutomaticDispatchPaused(userPaused)
            first.suspended = true
            first.draft = "durable offline follow-up"
            let accepted = await first.acceptMessage()
            precondition(accepted && service.startCalls == 0 &&
                         first.queuedTurns.first?.isUnsubmittedAdmission == true)
            first.disconnect()
            let reopened = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await reopened.load()
            if userPaused {
                precondition(reopened.queueUserPaused && service.startCalls == 0 &&
                    reopened.queuedTurns.count == 1)
                reopened.setQueueAutomaticDispatchPaused(false)
            }
            try await eventually { service.startCalls == 1 && reopened.activeTurnRecovery == nil &&
                reopened.queuedTurns.isEmpty && reopened.canSend }
            precondition(service.sent.first?.0 == "durable offline follow-up")
            reopened.disconnect()
        }
        print("PRODUCTION_OUTBOX_PASS restart delivers never-submitted entries and respects user pause")

        // Recovered terminal releases a transient safety pause independently
        // of history. The next admitted user message produces a real POST.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let files = LocalDataFileStore(instanceID: "verified-resume", accountScope: "account",
                sessionID: "test", rootDirectory: root)
            let store = ChatDraftStore(instanceID: "verified-resume", accountScope: "account",
                sessionID: "test", fileStore: files)
            let service = PendingRecoveryService()
            service.carriesRunSubmissionIdentity = true
            service.separatesRunAndHistory = true
            service.failStart = false
            service.completeEachSubmission = true
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await model.load()
            let receipt = ActiveTurnRecovery(runID: "previous", historyEnd: 1,
                knownIDs: ["old"], text: "earlier", attachmentPaths: [], terminalStatus: .completed)
            let encoded = try JSONEncoder().encode(receipt)
            precondition(store.saveActiveRun(encoded).succeeded)
            model.restoreAcceptedReceiptForTesting(receipt)
            model.observedRun.observe(.settled(runID: "previous", outcome: .completed))
            model.pauseQueueForRecovery()
            model.draft = "queued while resolving"
            let accepted = await model.acceptMessage()
            precondition(accepted && model.queueRecoveryPaused && service.startCalls == 0)
            service.failHistory = true
            service.terminalReplyOutput = "recovered answer"
            await model.refresh(silent: true)
            try await eventually { service.startCalls == 1 && model.activeTurnRecovery == nil &&
                model.queuedTurns.isEmpty && model.canSend }
            precondition(service.sent.first?.0 == "queued while resolving")
            model.disconnect()
        }
        print("PRODUCTION_OUTBOX_PASS verified completion resumes admitted follow-up without history")

        // Independent execution evidence must settle an accepted receipt
        // before a failed content request can re-lock a writable session.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let files = LocalDataFileStore(instanceID: "split-terminal", accountScope: "account",
                sessionID: "test", rootDirectory: root)
            let store = ChatDraftStore(instanceID: "split-terminal", accountScope: "account",
                sessionID: "test", fileStore: files)
            let service = PendingRecoveryService()
            service.carriesRunSubmissionIdentity = true
            service.separatesRunAndHistory = true
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await model.load()
            precondition(model.canSend)
            let receipt = ActiveTurnRecovery(runID: "verified", historyEnd: 1,
                knownIDs: ["old"], text: "first", attachmentPaths: [], terminalStatus: .completed)
            let encoded = try JSONEncoder().encode(receipt)
            precondition(store.saveActiveRun(encoded).succeeded)
            model.restoreAcceptedReceiptForTesting(receipt)
            model.observedRun.observe(.settled(runID: "verified", outcome: .completed))
            service.terminalReplyOutput = "final without history"
            service.failHistory = true
            await model.refresh(silent: true)
            precondition(model.canSend && model.activeTurnRecovery == nil,
                         "verified terminal and protected archive suffice in an authorized session")
            precondition(model.transcript.messages.contains { $0.content == "final without history" })
            precondition(store.loadRunArchives().value.count == 1)
            precondition(service.startCalls == 0, "terminal recovery is read-only")
            model.disconnect()
        }

        // A verified STOP with a failed archive write must retain both the
        // exact terminal receipt and the reply until protected storage works.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let files = LocalDataFileStore(instanceID: "stop-archive-fault", accountScope: "account",
                sessionID: "test", rootDirectory: root)
            let store = ChatDraftStore(instanceID: "stop-archive-fault", accountScope: "account",
                sessionID: "test", fileStore: files)
            let service = PendingRecoveryService()
            service.carriesRunSubmissionIdentity = true
            service.separatesRunAndHistory = true
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await model.load()
            model.setQueueAutomaticDispatchPaused(true)
            let receipt = ActiveTurnRecovery(runID: "stopped", historyEnd: 1,
                knownIDs: ["old"], text: "original", attachmentPaths: [])
            let encoded = try JSONEncoder().encode(receipt)
            precondition(store.saveActiveRun(encoded).succeeded)
            model.restoreAcceptedReceiptForTesting(receipt)
            model.streamID = receipt.runID
            model.streamActivity = .stopping
            model.stopAcknowledged = true
            model.observedRun = .active(runID: receipt.runID)
            model.buffer.messages.append(ChatMessage(id: "streaming:stopped", role: "assistant",
                content: "partial reply"))
            service.probeResults = [.terminal(.interrupted)]
            service.failHistory = true
            let historyCalls = service.historyCalls
            let archivePath = files.runArchiveURL(runID: receipt.runID)
            try Data("invalid archive fixture".utf8).write(to: archivePath)

            await model.verifyPendingStop()
            let persisted = try JSONDecoder().decode(ActiveTurnRecovery.self,
                from: store.loadActiveRun().value!)
            precondition(model.stopping && persisted.terminalStatus == .interrupted &&
                model.activeTurnRecovery == persisted &&
                model.observedRun == .settled(runID: receipt.runID, outcome: .interrupted))
            precondition(model.localRecordIssues[.runArchive] != nil &&
                model.canAcceptMessage && service.historyCalls == historyCalls && service.startCalls == 0)
            model.draft = "queued while completing STOP"
            let admitted = await model.acceptMessage()
            precondition(admitted && model.queuedTurns.last?.text == "queued while completing STOP")

            try FileManager.default.removeItem(at: archivePath)
            await model.verifyPendingStop()
            precondition(!model.stopping && model.activeTurnRecovery == nil &&
                store.loadActiveRun().value == nil && model.localRecordIssues[.runArchive] == nil)
            precondition(model.archivedRunReplies.first?.messages.contains { $0.content == "partial reply" } == true)
            precondition(service.historyCalls == historyCalls && service.probeCalls == 1 &&
                service.startCalls == 0 && model.queueUserPaused && model.queueRecoveryPaused)
            model.disconnect()
        }
        print("PRODUCTION_STOP_PASS exact terminal stays durable across archive failure without a history read")

        // Explicit legacy missing-status recovery must preserve a streamed
        // answer that the server has not returned in history. No synthetic
        // completed status and no replay of the original POST.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let files = LocalDataFileStore(instanceID: "missing-output", accountScope: "account",
                sessionID: "test", rootDirectory: root)
            let store = ChatDraftStore(instanceID: "missing-output", accountScope: "account",
                sessionID: "test", fileStore: files)
            let service = PendingRecoveryService()
            service.carriesRunSubmissionIdentity = true
            service.separatesRunAndHistory = true
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await model.load()
            let receipt = ActiveTurnRecovery(runID: "missing", historyEnd: 1,
                knownIDs: ["old"], text: "original", attachmentPaths: [])
            let encoded = try JSONEncoder().encode(receipt)
            precondition(store.saveActiveRun(encoded).succeeded)
            model.restoreAcceptedReceiptForTesting(receipt)
            model.unavailableRunStatusID = receipt.runID
            model.observedRun.observe(.unknown(runID: receipt.runID))
            model.buffer.messages.append(ChatMessage(id: "streaming:missing", role: "assistant",
                content: "locally retained reply"))
            service.statusUnknown = true
            service.unavailableRunID = receipt.runID
            service.allowUserRelease = true
            let released = await model.confirmEndedRunLocally()
            precondition(released && model.canSend && model.queueUserPaused)
            precondition(model.activeTurnRecovery == nil && service.startCalls == 0)
            let archived = try JSONDecoder().decode(RunReplyArchive.self,
                from: store.loadRunArchives().value[0].payload)
            precondition(archived.outcome == nil && archived.userConfirmedEnded == true)
            precondition(model.transcript.messages.contains { $0.content == "locally retained reply" })
            model.disconnect()
            let restored = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await restored.load()
            precondition(restored.canSend && restored.transcript.messages.contains {
                $0.content == "locally retained reply"
            })
            restored.disconnect()
        }

        // The real history coverage coordinator must reach a turn whose
        // user and answer are separated by 145 tool rows. No status or POST
        // authority is present in the joined content value.
        do {
            let service = PendingRecoveryService()
            service.historyPageLimit = 60
            service.rows = [["id": "user-1", "role": "user", "content": "long prompt"]]
            service.rows += (0..<145).map {
                ["id": "tool-row-\($0)", "role": "tool",
                 "tool_call_id": "tool-\($0)", "content": "done"]
            }
            service.rows.append(["id": "reply-1", "role": "assistant", "content": "exact answer"])
            let head = try await service.readHistoryPage(sessionID: "test", before: nil)
            let covered = try await HistorySyncCoordinator.cover(head: head, earliest: 0) {
                id, before in try await service.readHistoryPage(sessionID: id, before: before)
            }
            precondition(covered.olderOffset == 0 && covered.rawMessageEndIndex == 147 &&
                         covered.activeRunEvidence == .unknown && service.historyPageCalls == 2)
            let receipt = ActiveTurnRecovery(runID: "long-archive", historyEnd: 0,
                knownIDs: [], text: "long prompt", attachmentPaths: [],
                terminalStatus: .completed, pendingSendID: "local-long")
            let archived = RunReplyArchive.capture(scope: "fixture", sessionID: "test",
                receipt: receipt, outcome: .completed, projections: [], output: "exact answer")
            precondition(!archived.isRepresented(in: head))
            precondition(archived.isRepresented(in: covered))
            service.appendHeadOnOlderPage = true
            do {
                _ = try await HistorySyncCoordinator.cover(head: head, earliest: 0) {
                    id, before in try await service.readHistoryPage(sessionID: id, before: before)
                }
                preconditionFailure("changed history must not retire an archive")
            } catch { }
            precondition(service.startCalls == 0)
        }

        // An observed terminal Run has no local acceptance receipt. Preserve
        // exact content before any history GET, never synthesize a local user.
        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let files = LocalDataFileStore(instanceID: "observed-terminal", accountScope: "account",
                sessionID: "test", rootDirectory: root)
            let store = ChatDraftStore(instanceID: "observed-terminal", accountScope: "account",
                sessionID: "test", fileStore: files)
            let service = PendingRecoveryService()
            service.carriesRunSubmissionIdentity = true
            service.separatesRunAndHistory = true
            service.failHistory = true
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            model.readOnly = false
            model.streamID = "remote"
            model.observedRun = .settled(runID: "remote", outcome: .completed)
            model.buffer.messages = [
                ChatMessage(id: "streaming:remote-answer", role: "assistant", content: "observed answer")
            ]
            precondition(!model.finalizeArchivedRun(runID: "wrong", outcome: .completed))
            precondition(model.finalizeArchivedRun(runID: "remote", outcome: .completed))
            precondition(model.activeTurnRecovery == nil && model.pendingSend == nil &&
                model.archivedRunReplies.count == 1 && model.archivedRunReplies.first?.receipt == nil &&
                model.archivedRunReplies.first?.messages.count == 1 &&
                model.archivedRunReplies.first?.messages.first?.content == "observed answer")
            precondition(model.awaitingObservedSuccessorOf == "remote" && !model.canSend &&
                model.canAcceptMessage && service.historyCalls == 0 && service.startCalls == 0)
            model.disconnect()
            let restored = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            precondition(restored.archivedRunReplies.first?.runID == "remote")
            precondition(restored.archivedRunReplies.first?.messages.first?.role == "assistant")
            restored.disconnect()
        }

        // A later run cannot overwrite an observed terminal reply while
        // its archive write is still failing.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let files = LocalDataFileStore(instanceID: "observed-archive-fault", accountScope: "account",
                sessionID: "test", rootDirectory: root)
            let store = ChatDraftStore(instanceID: "observed-archive-fault", accountScope: "account",
                sessionID: "test", fileStore: files)
            let service = PendingRecoveryService()
            service.carriesRunSubmissionIdentity = true
            service.separatesRunAndHistory = true
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await model.load()
            let historyCalls = service.historyCalls
            model.streamID = "old-remote"
            model.observedRun = .settled(runID: "old-remote", outcome: .failed)
            model.buffer.messages.append(ChatMessage(id: "streaming:old-remote", role: "assistant",
                content: "partial remote reply"))
            let archivePath = files.runArchiveURL(runID: "old-remote")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data("invalid archive fixture".utf8).write(to: archivePath)
            service.active = "new-remote"
            service.failHistory = true

            await model.load()
            precondition(model.observedRun == .settled(runID: "old-remote", outcome: .failed) &&
                model.streamID == "old-remote" && service.historyCalls == historyCalls)
            precondition(model.archivedRunReplies.isEmpty && model.localRecordIssues[.runArchive] != nil &&
                model.buffer.messages.last?.content == "partial remote reply" && model.canAcceptMessage)

            try FileManager.default.removeItem(at: archivePath)
            await model.load()
            precondition(model.archivedRunReplies.first?.messages.first?.content == "partial remote reply" &&
                model.localRecordIssues[.runArchive] == nil)
            precondition(model.observedRun == .active(runID: "new-remote") &&
                !model.canSend && model.canAcceptMessage && service.startCalls == 0)
            model.disconnect()
        }
        print("PRODUCTION_ARCHIVE_PASS prior observed terminal output survives a later Run and storage failure")

        // Boundary-free archives from consecutive Runs are associated only
        // by a unique exact tool-call identity, never by repeated prompt text.
        do {
            let service = PendingRecoveryService()
            service.rows = [
                ["id": "u1", "role": "user", "content": "same"],
                ["id": "a1", "role": "assistant", "content": "answer",
                 "tool_calls": [["id": "call-first", "name": "lookup", "args": "{}"]]],
                ["role": "tool", "tool_call_id": "call-first", "name": "lookup", "content": "result"],
                ["id": "u2", "role": "user", "content": "same"],
                ["id": "a2", "role": "assistant", "content": "answer",
                 "tool_calls": [["id": "call-second", "name": "lookup", "args": "{}"]]],
                ["role": "tool", "tool_call_id": "call-second", "name": "lookup", "content": "result"]
            ]
            let snap = try await service.history(sessionID: "test", before: nil)
            let receipt = ActiveTurnRecovery(runID: "second", historyEnd: nil,
                knownIDs: [], text: "same", attachmentPaths: [],
                terminalStatus: .completed, pendingSendID: "local-second")
            let tool = snap.tools.first { $0.id == "call-second" }!
            let archive = RunReplyArchive(version: 1, scope: "fixture", sessionID: "test",
                receipt: receipt, outcome: .completed, createdAt: 1,
                messages: [ChatMessage(id: "local-second", role: "user", content: "same"),
                           ChatMessage(id: "local-answer", role: "assistant", content: "answer")],
                tools: [ChatTool(id: tool.id, name: tool.name, args: tool.args, result: tool.result,
                    done: tool.done, isError: tool.isError, afterMessageID: "local-answer")])
            precondition(archive.isRepresented(in: snap), "unique tool ID proves the exact turn despite a missing boundary")
            let ambiguous = RunReplyArchive(version: 1, scope: "fixture", sessionID: "test",
                receipt: receipt, outcome: .completed, createdAt: 1,
                messages: archive.messages, tools: [])
            precondition(!ambiguous.isRepresented(in: snap), "same text is not sufficient evidence")
            let competingReceipt = ActiveTurnRecovery(runID: "competing", historyEnd: 3,
                knownIDs: [], text: "same", attachmentPaths: [],
                terminalStatus: .completed, pendingSendID: "other-local")
            let competitor = RunReplyArchive.capture(scope: "fixture", sessionID: "test",
                receipt: competingReceipt, outcome: .completed, projections: [], output: "answer")
            precondition(!archive.isRepresented(in: snap, competing: [archive, competitor]),
                         "two archives cannot claim one canonical user")
            let observed = RunReplyArchive(version: 2, scope: "fixture", sessionID: "test",
                receipt: nil, observedRunID: "external", outcome: .completed, createdAt: 1,
                messages: [ChatMessage(id: "local-answer", role: "assistant", content: "answer")],
                tools: archive.tools)
            precondition(observed.valid(scope: "fixture", sessionID: "test", runID: "external"))
            precondition(observed.isRepresented(in: snap),
                "an observed Run can prove content by exact stable tool identity without a fake user")
            let noTool = RunReplyArchive(version: 2, scope: "fixture", sessionID: "test",
                receipt: nil, observedRunID: "external", outcome: .completed, createdAt: 1,
                messages: observed.messages, tools: [])
            precondition(!noTool.isRepresented(in: snap), "observed reply text alone cannot prove association")
            precondition(service.startCalls == 0)
        }

        // Lookback progresses beyond a single request budget, and retries
        // the failed page without fetching all previously covered pages again.
        do {
            let service = PendingRecoveryService()
            service.historyPageLimit = 10
            service.rows = (0..<95).map {
                ["id": "page-\($0)", "role": "user", "content": "message \($0)"]
            }
            let head = try await service.history(sessionID: "test", before: nil)
            var progress = HistorySyncCoordinator.Progress()
            let partial = try await HistorySyncCoordinator.cover(head: head, earliest: 0,
                progress: &progress, maxPages: 3) { id, before in
                    try await service.history(sessionID: id, before: before)
                }
            precondition(partial.olderOffset == 65 && service.historyPageCalls == 2)
            service.failOlderPageOnce = true
            do {
                _ = try await HistorySyncCoordinator.cover(head: head, earliest: 0,
                    progress: &progress, maxPages: 3) { id, before in
                        try await service.history(sessionID: id, before: before)
                    }
                preconditionFailure("transient page failure expected")
            } catch {}
            let resumed = try await HistorySyncCoordinator.cover(head: head, earliest: 0,
                progress: &progress, maxPages: 3) { id, before in
                    try await service.history(sessionID: id, before: before)
                }
            precondition(resumed.olderOffset == 45 && service.historyPageCalls == 5)
            precondition(resumed.rawMessageEndIndex == 95 && service.startCalls == 0)
        }

        // A lost status record is not authority to send, but must not hide
        // the canonical transcript when opening an otherwise empty model.
        do {
            let service = PendingRecoveryService()
            service.statusUnknown = true
            service.unavailableRunID = "expired-run"
            service.rows = [
                ["id": "sent", "role": "user", "content": "original"],
                ["id": "reply", "role": "assistant", "content": "already stored"]
            ]
            let model = NativeChatModel(sessionID: "test", api: service)
            model.automaticReconciliationUnavailableNanoseconds = 5_000_000
            model.automaticReconciliationSteadyNanoseconds = 3_000_000
            await model.load()
            precondition(model.transcript.messages.map(\.id) == ["sent", "reply"])
            precondition(model.uncertain && !model.canSend && service.startCalls == 0)
            precondition(model.latestRecoverySnapshot == nil, "unknown status cannot authorize history proof")
            let originalBoundary = model.confirmedHistoryEnd
            model.scheduleAutomaticReconciliation()
            precondition(model.unavailableRunStatusID == "expired-run" &&
                         model.automaticReconciliationTask != nil &&
                         model.presentationState.showsNotice,
                         "a missing run keeps sparse read-only recovery and visible uncertainty")
            let firstCalls = service.historyCalls
            service.rows.append(["id": "later", "role": "assistant", "content": "newly stored reply"])
            try await eventually { service.historyCalls >= firstCalls + 2 &&
                model.transcript.messages.last?.id == "later" }
            precondition(model.confirmedHistoryEnd == originalBoundary && model.latestRecoverySnapshot == nil,
                         "display-only history must never authorize settlement")
            // A delayed older or conflicting window cannot erase the new reply.
            let newerRows = service.rows
            service.rows = [["id": "sent", "role": "user", "content": "original"]]
            let staleCalls = service.historyCalls
            try await eventually { service.historyCalls > staleCalls }
            precondition(model.transcript.messages.last?.id == "later")
            service.rows = newerRows
            precondition(model.uncertain && !model.canSend && service.startCalls == 0,
                         "repeated missing status is not permission to send")
            model.draft = "follow-up while offline"
            let sent = await model.send()
            precondition(sent && model.queuedTurns.last?.text == "follow-up while offline" &&
                         model.draft.isEmpty && service.startCalls == 0,
                         "missing status blocks network dispatch, not local message acceptance")
            service.statusUnknown = false
            service.unavailableRunID = nil
            try await eventually { model.unavailableRunStatusID == nil && model.canSend }
            precondition(service.startCalls == 0,
                         "a later authoritative GET can restore sending without replay or manual refresh")
            model.disconnect()
            let stoppedCalls = service.historyCalls
            try await Task.sleep(nanoseconds: 20_000_000)
            precondition(service.historyCalls == stoppedCalls && model.automaticReconciliationTask == nil,
                         "disconnect stops sparse recovery")
        }

        // Status uncertainty may disable sending, not reading an adjacent
        // canonical history page. Periodic recovery cannot interrupt it.
        do {
            let service = PendingRecoveryService()
            service.statusUnknown = true
            service.unavailableRunID = "expired-paged"
            service.historyPageLimit = 2
            service.rows = (0..<6).map { ["id": "m\($0)", "role": "user", "content": "row \($0)"] }
            let model = NativeChatModel(sessionID: "test", api: service)
            model.automaticReconciliationUnavailableNanoseconds = 5_000_000
            model.automaticReconciliationSteadyNanoseconds = 3_000_000
            await model.load()
            precondition(model.transcript.messages.map(\.id) == ["m4", "m5"])
            precondition(model.canLoadOlderHistory && !model.canSend)
            service.holdHistory = true
            let paging = Task { await model.loadOlder() }
            try await eventually { service.historyWait != nil }
            let calls = service.historyCalls
            try await Task.sleep(nanoseconds: 25_000_000)
            precondition(service.historyCalls == calls && model.loadingOlder,
                         "automatic reconciliation must yield to a reader-owned page")
            service.holdHistory = false
            let page = try ChatSnapshot(data: JSONSerialization.data(withJSONObject: [
                "session_id": "test", "messages": Array(service.rows[2..<4]),
                "_messages_offset": 2, "read_only": false
            ]), runStatusUnknown: true, unavailableRunID: "expired-paged")
            service.historyWait?.resume(returning: page)
            service.historyWait = nil
            await paging.value
            precondition(model.transcript.messages.map(\.id) == ["m2", "m3", "m4", "m5"])
            precondition(model.olderOffset == 2 && model.confirmedHistoryEnd == nil &&
                         model.latestRecoverySnapshot == nil && model.uncertain && !model.canSend &&
                         service.startCalls == 0,
                         "unverified reading must not create sending or settlement authority")
            model.disconnect()
        }

        // A confirmed terminal status must survive an unreachable final GET,
        // relaunch, and status expiry. Old receipts decode with nil evidence.
        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("HermesTerminalProof-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let files = LocalDataFileStore(instanceID: "terminal", accountScope: "account",
                sessionID: "test", rootDirectory: root)
            let store = ChatDraftStore(instanceID: "terminal", accountScope: "account",
                sessionID: "test", fileStore: files)
            let receipt = ActiveTurnRecovery(runID: "verified-run", historyEnd: 0,
                knownIDs: [], text: "request", attachmentPaths: [])
            let encoded = try JSONEncoder().encode(receipt)
            precondition(store.saveActiveRun(encoded).succeeded)
            let service = PendingRecoveryService()
            service.carriesRunSubmissionIdentity = true
            service.separatesRunAndHistory = true
            service.probeResults = [.terminal(.failed)]
            service.failHistoryAfterProbe = true
            let first = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await first.load()
            try await eventually {
                first.activeTurnRecovery == nil &&
                    first.archivedRunReplies.contains {
                        $0.runID == "verified-run" && $0.outcome == .failed
                    }
            }
            // 终态由 exact-Run 接口确认并已落盘，这一轮就结束了。后面那次
            // 「取回复正文」的 GET 失败只影响显示，不该再让会话处于「不确定」
            // （任务书 4.4）。同一段里 783 行对同一份 receipt 的断言是 `canSend`
            // ——更不确定的 probe 反而放行，说明 772 钉的是错的那条。
            //
            // The protected archive preserves the exact terminal reply before
            // the receipt retires. The forced content failure is display debt,
            // not permission to relock a writable session.
            precondition(!first.uncertain && first.canSend && service.startCalls == 0,
                         "a confirmed terminal stays sendable when the final GET fails")
            first.disconnect()
            precondition(store.loadActiveRun().value == nil,
                         "the terminal receipt retires only after its protected archive is durable")
            let resumedService = PendingRecoveryService()
            resumedService.carriesRunSubmissionIdentity = true
            resumedService.separatesRunAndHistory = true
            resumedService.failHistory = true
            let resumed = NativeChatModel(sessionID: "test", api: resumedService, draftStore: store)
            await resumed.load()
            precondition(resumed.activeTurnRecovery == nil &&
                         resumed.archivedRunReplies.contains {
                             $0.runID == "verified-run" && $0.outcome == .failed
                         })
            precondition(resumed.canSend && resumedService.probeCalls == 0
                && resumedService.startCalls == 0)
            resumed.disconnect()
        }
        print("PENDING_PASS exact terminal proof survives failed history and restart")

        do {
            let service = PendingRecoveryService()
            service.separatesRunAndHistory = true
            service.failHistory = true
            let model = NativeChatModel(sessionID: "test", api: service)
            await model.load()
            try await eventually { service.historyCalls == 1 }
            precondition(!model.historyFresh && model.canSend && model.canAcceptMessage &&
                         service.startCalls == 0,
                         "an independently absent Run keeps a content GET failure from locking send")
            model.disconnect()
        }
        print("PENDING_PASS content failure without unresolved execution remains sendable")

        do {
            let defaults = UserDefaults(suiteName: "HermesDraftRace-" + UUID().uuidString)!
            let store = ChatDraftStore(instanceID: "draft-race", sessionID: "test", defaults: defaults)
            store.save("original")
            let model = NativeChatModel(sessionID: "test", api: PendingRecoveryService(), draftStore: store)
            store.save("newer composer text")
            model.clearOriginalDraft("original")
            precondition(store.load() == "newer composer text")
            store.save("original")
            model.clearOriginalDraft("original")
            precondition(store.load().isEmpty)
        }
        print("PENDING_PASS receipt cannot erase a newer durable composer draft")

        do {
            let defaults = UserDefaults(suiteName: "HermesFinalLag-" + UUID().uuidString)!
            let store = ChatDraftStore(instanceID: "final-lag", sessionID: "test", defaults: defaults)
            let receipt = ActiveTurnRecovery(runID: "final-lag", historyEnd: 0,
                knownIDs: [], text: "original", attachmentPaths: [])
            let encoded = try JSONEncoder().encode(receipt)
            precondition(store.saveActiveRun(encoded).succeeded)
            let service = PendingRecoveryService()
            service.probeResults = [.terminal(.completed)]
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await model.load()
            try await eventually { model.activeTurnRecovery?.terminalStatus == .completed }
            try await eventually { model.activeRunProbeTask == nil }
            // 终态已确认，这一轮就结束了；回复正文还没写进历史只影响显示。
            // 三十行之后（历史补齐）断言的是 `canSend`，此处若继续要求
            // `uncertain`，就是同一份终态证据给出两个相反结论。
            // 未同步的凭证必须留着（`loadActiveRun` 非空），这一条不变。
            let state = "uncertain=\(model.uncertain) " +
                "disposition=\(model.submissionDisposition.label) " +
                "observedRun=\(model.observedRun.label) " +
                "pendingSend=\(String(describing: model.pendingSend)) " +
                "terminal=\(String(describing: model.activeTurnRecovery?.terminalStatus)) " +
                "storage=\(model.outboxStorageHealth.label) " +
                "stageCleanupFailed=\(model.stageCleanupFailed) " +
                "attachmentOwnershipUnverified=\(model.messageOutbox.attachmentOwnershipUnverified) " +
                "historyFresh=\(model.historyFresh) readOnly=\(model.readOnly) " +
                "probeCalls=\(service.probeCalls)"
            precondition(!model.uncertain && store.loadActiveRun().value != nil,
                         "a confirmed terminal must not stay uncertain while the reply is unsynced: \(state)")
            service.rows = [
                ["id": "sent", "role": "user", "content": "original"],
                ["id": "reply", "role": "assistant", "content": "final"]
            ]
            await model.refresh(silent: true)
            try await eventually { model.activeTurnRecovery == nil }
            precondition(model.canSend && service.startCalls == 0 && service.probeCalls == 1)
            model.disconnect()
        }
        print("PENDING_PASS completed receipt waits for matching final history")

        // Completed streamed reply with the user row beyond the newest page.
        // A transient older-page failure must not strand the original receipt.
        do {
            let service = PendingRecoveryService()
            service.historyPageLimit = 60
            service.rows = [["id": "sent", "role": "user", "content": "long task"]]
            service.rows += (0..<180).map { index in
                ["id": "tool-\(index)", "role": "tool",
                 "tool_call_id": "tool-\(index)", "content": "completed"]
            }
            service.rows.append(["id": "answer", "role": "assistant", "content": "complete streamed answer"])
            service.failOlderPageOnce = true
            let model = NativeChatModel(sessionID: "test", api: service)
            model.restoreAcceptedReceiptForTesting(ActiveTurnRecovery(runID: "long-terminal", historyEnd: 0,
                knownIDs: [], text: "long task", attachmentPaths: [], terminalStatus: .completed))
            model.streamID = "long-terminal"
            model.buffer.messages = [ChatMessage(id: "streaming:long-terminal", role: "assistant",
                content: "complete streamed answer")]
            model.buffer.terminal = true
            model.observedRun.observe(.settled(runID: "long-terminal", outcome: .completed))
            model.automaticReconciliationDelaysNanoseconds = [2_000_000]
            model.automaticReconciliationSteadyNanoseconds = 4_000_000
            model.automaticDeepRecoveryRetryNanoseconds = 8_000_000
            await model.load(silent: true)
            precondition(model.error == nil && model.latestRecoverySnapshot?.olderOffset == 122 &&
                         model.buffer.messages.last?.id == "streaming:long-terminal" && !model.canSend,
                         "valid partial head must survive final-history gate without losing visible reply")
            try await eventually { model.activeTurnRecovery == nil && model.canSend &&
                model.automaticReconciliationTask == nil }
            precondition(model.buffer.messages.last?.id == "answer" &&
                         service.historyPageCalls >= 4 && service.startCalls == 0,
                         "same-head pagination recovers after transient failure and stops polling")
            let calls = service.historyCalls
            try await Task.sleep(nanoseconds: 20_000_000)
            precondition(service.historyCalls == calls && model.queueRecoveryPaused)
            model.disconnect()
        }
        print("PENDING_PASS completed streamed long reply converges after same-head pagination retry")

        // Force a one-page work budget: the next tick must continue at the
        // previous cursor, not restart at the newest page.
        do {
            let service = PendingRecoveryService()
            service.historyPageLimit = 3
            service.rows = [["id": "sent", "role": "user", "content": "long task"]]
            service.rows += (0..<16).map { ["id": "tool-\($0)", "role": "tool", "content": "done"] }
            service.rows.append(["id": "reply", "role": "assistant", "content": "complete"])
            // A second legitimate turn cannot erase exact terminal proof.
            service.rows += [["id": "other-user", "role": "user", "content": "other"],
                             ["id": "other-reply", "role": "assistant", "content": "other answer"]]
            let model = NativeChatModel(sessionID: "test", api: service)
            model.restoreAcceptedReceiptForTesting(ActiveTurnRecovery(runID: "multi-page", historyEnd: 0,
                knownIDs: [], text: "long task", attachmentPaths: [], terminalStatus: .completed))
            model.recoveryPagesPerPass = 1
            model.automaticReconciliationDelaysNanoseconds = [2_000_000]
            model.automaticReconciliationSteadyNanoseconds = 4_000_000
            await model.load()
            try await eventually { model.canSend && model.activeTurnRecovery == nil &&
                model.automaticReconciliationTask == nil }
            precondition(service.historyPageCalls >= 6 && service.historyPageCalls <= 8 &&
                         service.startCalls == 0 && model.queueRecoveryPaused,
                         "resumable compact proof must converge, with exact terminal and no replay")
            model.disconnect()
        }
        print("PENDING_PASS multi-pass history budget and exact terminal with a later independent user turn")

        // Gateway local index absence is not a remote execution result.
        // Even a perfectly matching canonical reply must not unlock until
        // the exact Run reports a terminal state.
        do {
            let service = PendingRecoveryService()
            service.carriesRunSubmissionIdentity = true
            service.rows = [["id": "sent", "role": "user", "content": "original"],
                            ["id": "reply", "role": "assistant", "content": "answer"]]
            let model = NativeChatModel(sessionID: "test", api: service)
            model.restoreAcceptedReceiptForTesting(ActiveTurnRecovery(runID: "gateway-exact", historyEnd: 0,
                knownIDs: [], text: "original", attachmentPaths: []))
            await model.load()
            if let probe = model.activeRunProbeTask { await probe.value }
            precondition(!model.canSend && model.activeTurnRecovery != nil && service.startCalls == 0)
            service.probeResults = [.terminal(.completed)]
            await model.refresh(silent: true)
            try await eventually { model.canSend && model.activeTurnRecovery == nil }
            precondition(service.startCalls == 0 && model.queueRecoveryPaused)
            model.disconnect()
        }
        print("PENDING_PASS gateway local absence cannot replace exact terminal proof")

        // Missing status is still not terminal. Explicit external confirmation
        // can retire a matching receipt, not a running or unrelated Run.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let files = LocalDataFileStore(instanceID: "manual", accountScope: "account",
                sessionID: "test", rootDirectory: root)
            let store = ChatDraftStore(instanceID: "manual", accountScope: "account",
                sessionID: "test", fileStore: files)
            let receipt = ActiveTurnRecovery(runID: "expired-manual", historyEnd: 0,
                knownIDs: [], text: "original", attachmentPaths: [])
            let encoded = try JSONEncoder().encode(receipt)
            precondition(store.saveActiveRun(encoded).succeeded)
            let service = PendingRecoveryService()
            service.statusUnknown = true
            service.unavailableRunID = receipt.runID
            service.probeResults = [.unresolved]
            service.rows = [["id": "sent", "role": "user", "content": "original"],
                            ["id": "reply", "role": "assistant", "content": "answer"]]
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await model.load()
            if let probe = model.activeRunProbeTask { await probe.value }
            precondition(model.canConfirmEndedRunLocally && !model.canSend && service.userReleaseCalls == 0)
            let denied = await model.confirmEndedRunLocally()
            precondition(!denied && model.activeTurnRecovery == receipt && !model.canSend)
            service.allowUserRelease = true
            let confirmed = await model.confirmEndedRunLocally()
            precondition(confirmed && model.canSend && store.loadActiveRun().value == nil &&
                         model.queueUserPaused && model.automaticReconciliationTask == nil &&
                         service.startCalls == 0 && service.userReleaseCalls == 2)
            model.disconnect()
            let restored = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await restored.load()
            precondition(restored.canSend && restored.queueUserPaused && service.startCalls == 0)
            service.failStart = false
            service.carriesRunSubmissionIdentity = true
            restored.draft = "a new explicit message"
            let accepted = await restored.send()
            precondition(accepted && restored.queuedTurns.last?.text == "a new explicit message" &&
                         service.startCalls == 0,
                         "a user's paused queue still accepts new messages without sending")
            restored.setQueueAutomaticDispatchPaused(false)
            try await eventually { service.startCalls == 1 }
            precondition(service.sent.last?.0 == "a new explicit message",
                         "the original session can actually submit a new turn after explicit resume")
            restored.disconnect()
        }
        print("PENDING_PASS explicit same-session release of a missing Run, failure and restart")

        // The original keyed POST response was lost. A visible user row alone
        // is delivery proof, not permission to send another request.
        do {
            let service = PendingRecoveryService()
            service.carriesRunSubmissionIdentity = true
            let model = NativeChatModel(sessionID: "test", api: service)
            await model.load()
            model.draft = "lost response"
            _ = await model.send()
            service.rows += [["id": "sent", "role": "user", "content": "lost response"],
                             ["id": "reply", "role": "assistant", "content": "answer"]]
            let result = await model.reconcilePending()
            precondition(result == .delivered && !model.pendingDeliveryIsVerified &&
                         !model.canConfirmPendingEndedLocally && model.canSend &&
                         model.pendingSend == nil && model.activeTurnRecovery == nil &&
                         service.startCalls == 1,
                         "one exact canonical user row and reply settle delivery without replaying POST")
            model.disconnect()
        }
        print("PENDING_PASS keyed canonical reply settles content without inventing execution completion")

        do {
            let service = PendingRecoveryService()
            service.carriesRunSubmissionIdentity = true
            let model = NativeChatModel(sessionID: "test", api: service)
            await model.load()
            model.draft = "lost response without reply"
            _ = await model.send()
            service.rows += [["id": "sent", "role": "user", "content": "lost response without reply"]]
            let result = await model.reconcilePending()
            precondition(result == .failed && model.pendingDeliveryIsVerified &&
                         model.canConfirmPendingEndedLocally && !model.canSend &&
                         !model.canResendPending && model.pendingSend != nil &&
                         service.startCalls == 1,
                         "a user row without a reply retains fail-closed execution state")
            model.disconnect()
        }
        print("PENDING_PASS keyed user row without reply remains fail-closed")

        // Restore a crash between queue and PendingSend commits. Recovery
        // reuses the original identity for read-only proof, never sends it.
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let files = LocalDataFileStore(instanceID: "orphan-key", accountScope: "account",
                sessionID: "test", rootDirectory: root)
            let store = ChatDraftStore(instanceID: "orphan-key", accountScope: "account",
                sessionID: "test", fileStore: files)
            let key = RunSubmissionIdentity.make()
            let orphan = ChatQueuedTurn(id: "orphan", text: "queued", attachments: [],
                composerText: "queued", origin: .userInput, automaticAfterStreamID: nil,
                delivery: .submitting, historyEnd: 0, knownIDs: [], submittedAt: 1, submissionKey: key)
            let encoded = ChatSendQueueCodec.encode([orphan])!
            precondition(store.saveQueued(encoded).succeeded)
            let service = PendingRecoveryService()
            service.rows = [["id": "sent", "role": "user", "content": "queued"],
                            ["id": "answer", "role": "assistant", "content": "complete"]]
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: store)
            await model.load()
            precondition(model.pendingSend?.id == "local-recovered-" + orphan.id &&
                         model.pendingSend?.submissionKey == key &&
                         model.pendingSend?.queuedTurnID == orphan.id && !model.canSend &&
                         model.pendingSend?.createdAt == orphan.submittedAt &&
                         model.pendingSend?.historyEnd == orphan.historyEnd &&
                         model.pendingSend?.knownIDs == orphan.knownIDs &&
                         model.pendingDeliveryIsVerified && service.startCalls == 0)
            let confirmed = await model.confirmDeliveredPendingEndedLocally()
            precondition(confirmed && model.canSend && model.pendingSend == nil &&
                         model.queuedTurns.isEmpty && service.startCalls == 0 && model.queueUserPaused)
            model.disconnect()
        }
        print("PENDING_PASS orphaned keyed queue reconstructs exact pending proof and never resends")

        // Long-running agent: a single answer can be separated from its
        // accepted user message by >60 invisible tool rows. A normal GET must
        // remain fail-closed; manual read-only pagination may prove completion.
        for scenario in ["complete", "background-notice", "mislabelled-user",
                         "second-user", "changed-tail", "still-running", "other-run"] {
            let longRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("HermesLongRun-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: longRoot) }
            let longFiles = LocalDataFileStore(
                instanceID: "long", accountScope: "account",
                sessionID: "test", rootDirectory: longRoot)
            let longStore = ChatDraftStore(instanceID: "long", accountScope: "account",
                                           sessionID: "test", fileStore: longFiles)
            let receipt = ActiveTurnRecovery(runID: "long-run", historyEnd: 0,
                knownIDs: [], text: "long task", attachmentPaths: [])
            let encodedReceipt = try JSONEncoder().encode(receipt)
            precondition(longStore.saveActiveRun(encodedReceipt).succeeded)
            let service = PendingRecoveryService()
            service.historyPageLimit = 60
            service.rows = [["id": "new-user", "role": "user", "content": "long task"]]
            service.rows += (0..<145).map { index in
                ["id": "tool-\(index)", "role": "tool",
                 "tool_call_id": "tool-\(index)", "content": "completed"]
            }
            if scenario == "second-user" {
                service.rows.insert(["id": "extra-user", "role": "user", "content": "another submission"],
                                    at: 80)
            }
            if scenario == "mislabelled-user" {
                service.rows.insert(["id": "labelled-user", "role": "user",
                                     "content": "genuine user question",
                                     "display_kind": "internal_notification"], at: 80)
            }
            service.rows.append(["id": "last-answer", "role": "assistant", "content": "completed"])
            if scenario == "background-notice" {
                service.rows.append(["id": "background", "role": "user",
                                     "content": "[OUT-OF-BAND USER MESSAGE — notification]\nStatus update\n[/OUT-OF-BAND USER MESSAGE]",
                                     "display_kind": "internal_notification"])
            }
            service.appendHeadOnOlderPage = scenario == "changed-tail"
            if scenario == "still-running" { service.active = "long-run" }
            if scenario == "other-run" { service.active = "newer-run" }
            let model = NativeChatModel(sessionID: "test", api: service, draftStore: longStore)
            await model.load()
            if let probe = model.activeRunProbeTask { await probe.value }
            precondition(!model.canSend && service.startCalls == 0,
                         "60-row tail must not release the send lock or replay a POST")
            let verified = await model.reconcileLongAcceptedRun()
            if scenario == "complete" || scenario == "background-notice" {
                precondition(verified && model.canSend
                             && longStore.loadActiveRun().value == nil,
                             "contiguous long history and stable tail must settle receipt")
            } else {
                precondition(!verified && !model.canSend
                             && longStore.loadActiveRun().value != nil,
                             "ambiguous/changed long history must remain fail-closed")
            }
            if scenario == "still-running" || scenario == "other-run" {
                precondition(service.historyPageCalls == 0 && service.startCalls == 0,
                             "a live current or competing run prevents lookback")
            } else {
                precondition(service.historyPageCalls >= 2 && service.startCalls == 0,
                             "verification pages history without replaying a POST")
            }
            model.disconnect()
        }
        print("PENDING_PASS long-run history pagination, interleaved user and changed tail")

        let busyService = PendingRecoveryService()
        let busy = NativeChatModel(sessionID: "test", api: busyService)
        await busy.load()
        busy.draft = "same"
        await busy.send()
        busyService.holdHistory = true
        let checking = Task { await busy.reconcilePending() }
        try await eventually { busyService.historyWait != nil }
        precondition(!busy.canResendPending && !busy.canSend)
        let inFlightGeneration = busy.revision
        await busy.refresh(silent: true)
        precondition(busy.reconciling && busy.revision == inFlightGeneration,
                     "ordinary refresh cannot revoke the pending reconciliation owner")
        busy.discardPending()
        precondition(busy.transcript.messages.last?.delivery == .unconfirmed,
                     "discard must not race an in-flight reconciliation")
        let blockedRetry = await busy.resendPending()
        precondition(!blockedRetry && busyService.startCalls == 1)
        let snapshot = try ChatSnapshot(data: JSONSerialization.data(withJSONObject: [
            "session_id": "test", "messages": busyService.rows, "read_only": false
        ]))
        busyService.historyWait?.resume(returning: snapshot)
        busyService.historyWait = nil
        let checked = await checking.value
        precondition(checked == .absent && busy.canResendPending)
        busy.disconnect()
        print("PENDING_PASS in-flight GET locks retry and discard until its authoritative result")
    }
}
