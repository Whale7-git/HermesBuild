import Foundation

extension ModelTests {
    static func outboxTimelineOverlayTests() throws {
        var outbox = MessageOutbox()
        let accepted = ChatQueuedTurn(text: "Waiting for its turn", attachments: [],
            composerText: "Waiting for its turn", origin: .userInput, automaticAfterStreamID: nil,
            delivery: .accepted, admittedAt: 1, acceptedRunID: "run-next")
        precondition(outbox.commit([accepted], to: nil).succeeded)
        var transcript = ChatTranscript()
        transcript.messages = (0..<145).map {
            ChatMessage(id: "history-\($0)", role: "assistant", content: "Previous tool result")
        }
        try transcript.apply(SSEFrame(event: "token", data: #"{"text":"First"}"#, id: nil))
        var overlay = OutboxTimelineOverlay()
        let initial = overlay.rows(outbox: outbox, transcript: transcript)
        precondition(initial.map(\.id) == [accepted.localMessageID])
        let structure = transcript.transcriptStructureID
        try transcript.apply(SSEFrame(event: "token", data: #"{"text":" next"}"#, id: nil))
        precondition(transcript.transcriptStructureID == structure
                     && overlay.rows(outbox: outbox, transcript: transcript) == initial,
                     "streaming text keeps the accepted Outbox row stable")
        transcript.messages.append(ChatMessage(id: accepted.localMessageID,
            role: "user", content: accepted.text))
        precondition(overlay.rows(outbox: outbox, transcript: transcript).isEmpty,
                     "canonical ownership removes the duplicate display row")
        transcript.messages.removeLast()
        precondition(overlay.rows(outbox: outbox, transcript: transcript) == initial)
        precondition(outbox.commit([], to: nil).succeeded)
        precondition(overlay.rows(outbox: outbox, transcript: transcript).isEmpty,
                     "removing an Outbox entry invalidates its display row")
        let receipt = ActiveTurnRecovery(
            runID: "accepted-run", historyEnd: 1,
            knownIDs: ["old-user", "old-answer"], text: "accepted text",
            attachmentPaths: [], pendingSendID: "accepted-local",
            queuedTurnID: nil, submissionKey: "key", submittedAt: 2)
        outbox.acceptedReceipt = receipt
        transcript.messages = [
            ChatMessage(id: "old-user", role: "user", content: "old", sourceIndex: 0),
            ChatMessage(id: "old-answer", role: "assistant", content: "old answer", sourceIndex: 1)
        ]
        let acceptedOnly = overlay.rows(outbox: outbox, transcript: transcript)
        precondition(acceptedOnly.map(\.id) == ["accepted-local"]
                     && acceptedOnly.first?.delivery == .accepted,
                     "accepted receipt keeps its user bubble without canonical history")
        transcript.messages.append(ChatMessage(
            id: "canonical-accepted", role: "user", content: "accepted text",
            sourceIndex: 2, delivery: .confirmed))
        precondition(overlay.rows(outbox: outbox, transcript: transcript).isEmpty,
                     "one exact canonical row retires the accepted display fallback")
        transcript.messages.append(ChatMessage(
            id: "ambiguous-accepted", role: "user", content: "accepted text",
            sourceIndex: 3, delivery: .confirmed))
        precondition(overlay.rows(outbox: outbox, transcript: transcript).map(\.id) == ["accepted-local"],
                     "ambiguous canonical rows preserve the local accepted bubble")
        print("OUTBOX_TIMELINE_OVERLAY_PASS")
    }

    static func outboxQueueMutationTests() {
        let first = ChatQueuedTurn(
            id: "first", text: "first", attachments: [],
            composerText: "first", origin: .userInput,
            automaticAfterStreamID: "stream-a", admittedAt: 1)
        let second = ChatQueuedTurn(
            id: "second", text: "second", attachments: [],
            composerText: "second", origin: .userInput,
            automaticAfterStreamID: "stream-a", admittedAt: 2)
        let accepted = ChatQueuedTurn(
            id: "accepted", text: "accepted", attachments: [],
            composerText: "accepted", origin: .userInput,
            automaticAfterStreamID: nil, delivery: .accepted,
            admittedAt: 3, acceptedRunID: "run-accepted")
        let submitting = ChatQueuedTurn(
            id: "submitting", text: "submitting", attachments: [],
            composerText: "submitting", origin: .userInput,
            automaticAfterStreamID: nil, delivery: .submitting,
            admittedAt: 4)

        var outbox = MessageOutbox()
        precondition(outbox.commit([first, second, accepted, submitting], to: nil).succeeded)

        precondition(outbox.removingQueuedTurn(id: "first") ==
            .replacement([second, accepted, submitting]))
        precondition(outbox.removingQueuedTurn(id: "accepted") == .rejected(.protected))
        precondition(outbox.removingQueuedTurn(id: "submitting") == .rejected(.protected))
        precondition(outbox.removingQueuedTurn(id: "missing") == .rejected(.missing))

        guard case .replacement(let edited) = outbox.editingQueuedTurn(
            id: "first", composerText: "edited", attachmentOnlyText: "Attachment") else {
            preconditionFailure("a waiting row must be editable")
        }
        precondition(edited.first?.text == "edited" &&
            edited.first?.automaticAfterStreamID == "stream-a" &&
            edited.first?.admittedAt == first.admittedAt,
            "editing preserves the admitted request identity and stream dependency")
        precondition(outbox.editingQueuedTurn(
            id: "accepted", composerText: "edited",
            attachmentOnlyText: "Attachment") == .rejected(.invalid))

        guard case .replacement(let updated) = outbox.updatingQueuedTurn(
            id: "second", text: " updated ") else {
            preconditionFailure("a waiting row must accept non-empty text")
        }
        precondition(updated[1].text == "updated" &&
            updated[1].submissionKey == nil &&
            updated[1].historyEnd == nil,
            "text replacement clears submission proof while retaining row identity")
        precondition(outbox.updatingQueuedTurn(id: "second", text: " ") == .rejected(.invalid))
        precondition(outbox.updatingQueuedTurn(
            id: "accepted", text: "edited") == .rejected(.protected))

        var movableOutbox = MessageOutbox()
        precondition(movableOutbox.commit([first, second, accepted], to: nil).succeeded)
        guard case .replacement(let moved) = movableOutbox.movingQueuedTurn(
            id: "second", before: "first") else {
            preconditionFailure("waiting rows may move when no POST is in flight")
        }
        precondition(moved.map(\.id) == ["accepted", "second", "first"])
        precondition(outbox.movingQueuedTurn(id: "second", before: "first") ==
            .rejected(.protected))
        precondition(movableOutbox.movingQueuedTurn(
            id: "first", before: "first") == .rejected(.invalid))
        precondition(movableOutbox.movingQueuedTurn(
            id: "accepted", before: "first") == .rejected(.missing))
        precondition(movableOutbox.movingQueuedTurn(
            id: "first", before: "missing") == .rejected(.missing))

        precondition(outbox.replacingQueuedTurns([]) == .rejected(.protected))
        precondition(outbox.replacingQueuedTurns([first, first, accepted, submitting]) ==
            .rejected(.invalid))
        precondition(outbox.replacingQueuedTurns([first, second, accepted]) ==
            .rejected(.protected))
        var changedAccepted = accepted
        changedAccepted.text = "changed"
        precondition(outbox.replacingQueuedTurns(
            [first, second, changedAccepted, submitting]) == .rejected(.conflicting))
        precondition(movableOutbox.replacingQueuedTurns(
            [second, first, accepted]) ==
            .replacement([accepted, second, first]))
        precondition(outbox.replacingQueuedTurns(
            [second, first, accepted, submitting]) ==
            .replacement([accepted, submitting, second, first]),
            "unrelated queue edits preserve the exact in-flight row")
        var changedSubmitting = submitting
        changedSubmitting.text = "changed"
        precondition(outbox.replacingQueuedTurns(
            [second, first, accepted, changedSubmitting]) == .rejected(.conflicting),
            "a bulk replacement cannot rewrite an in-flight request")

        let unchanged = outbox.entries
        precondition(outbox.replacingQueuedTurns(Array(repeating: first, count: 21)) ==
            .rejected(.invalid))
        precondition(outbox.entries == unchanged,
            "pure queue policies never publish a rejected snapshot")
        print("OUTBOX_QUEUE_MUTATION_POLICY_PASS")
    }

    @MainActor static func outboxDeliveryTests() {
        let model = NativeChatModel(sessionID: "policy", api: DeliveryPolicyService())
        model.conversationStore.executionAuthorityVerified = true
        model.readOnly = false
        var checks = 0
        func expect(_ condition: @autoclosure () -> Bool, _ why: String) {
            checks += 1
            precondition(condition(), why)
        }
        // Exercise the real model's admission and POST checks, with no
        // synthetic aggregate gate duplicating the production policy.
        expect(model.canSend && model.canAcceptMessage, "initial message may be admitted and dispatched")
        for outcome in [RunTerminalStatus.completed, .failed, .cancelled, .interrupted] {
            model.observedRun = .settled(runID: "r", outcome: outcome)
            for fresh in [false, true] {
                model.historyFresh = fresh
                expect(model.canSend && !model.uncertain, "terminal authority is independent of history")
                for pending in [OutboxDeliveryDisposition.reconciling, .awaitingDecision, .acceptedUnretired] {
                    model.submissionDisposition = pending
                    expect(!model.canSend && model.canAcceptMessage, "unresolved POST prevents duplicate mutation, not admission")
                }
                model.submissionDisposition = .absent
                expect(model.canSend, "positive absence removes the delivery constraint")
                model.submissionDisposition = .none
                model.outboxStorageHealth = .degraded(reason: "disk")
                expect(!model.canSend && model.canAcceptMessage && !model.uncertain,
                       "local storage degradation blocks mutation without claiming reply delivery is unknown")
                model.outboxStorageHealth = .ok
            }
        }
        for run in [GatewayRunObservation.active(runID: "r"), .unknown(runID: "r"), .unknown(runID: nil)] {
            model.observedRun = run
            expect(!model.canSend && model.canAcceptMessage, "Run observation cannot block composer admission")
        }
        model.observedRun = .settled(runID: "r", outcome: .completed)
        for late in [GatewayRunObservation.unknown(runID: "r"), .unknown(runID: nil),
                     .active(runID: "r"), .settled(runID: "r", outcome: .failed), .none] {
            model.observedRun.observe(late)
            expect(model.observedRun == .settled(runID: "r", outcome: .completed),
                   "late same-Run observation cannot revoke terminal authority")
        }
        model.observedRun = .none
        model.observedRun.observe(.unknown(runID: "r2"))
        expect(!model.canSend && model.canAcceptMessage, "new unresolved Run blocks only network mutation")
        model.observedRun.observe(.settled(runID: "r2", outcome: .cancelled))
        expect(model.canSend && model.canAcceptMessage, "exact terminal settles independently")
        model.disconnect()

        let ownershipRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("HermesAttachmentOwnership-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: ownershipRoot) }
        let ownershipFiles = LocalDataFileStore(
            instanceID: "attachment-ownership", accountScope: "account",
            sessionID: "policy", rootDirectory: ownershipRoot)
        let ownershipStore = ChatDraftStore(
            instanceID: "attachment-ownership", accountScope: "account",
            sessionID: "policy", fileStore: ownershipFiles)
        var outbox = MessageOutbox()
        let legacySuite = "HermesLegacyOutbox-" + UUID().uuidString
        let legacyDefaults = UserDefaults(suiteName: legacySuite)!
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        let legacyStore = ChatDraftStore(
            instanceID: "legacy-outbox", accountScope: "account",
            sessionID: "policy", defaults: legacyDefaults)
        let legacyTurn = ChatQueuedTurn(
            text: "legacy", attachments: [], composerText: "legacy",
            origin: .userInput, automaticAfterStreamID: nil, delivery: .waiting,
            admittedAt: 1)
        expect(outbox.commit([legacyTurn], to: legacyStore).succeeded &&
               !outbox.storageNeedsAttention && !outbox.blocksNetworkMutation,
               "a legacy store without protected stage ownership cannot invent a cleanup failure")
        outbox.markAttachmentOwnershipUnverified()
        expect(!outbox.hasUnresolvedDelivery && outbox.blocksNetworkMutation &&
               outbox.storageNeedsAttention && outbox.storageHealth == .ok,
               "unreadable recovery records block mutation without inventing an unknown reply")
        outbox.storageHealth = .degraded(reason: "diskWrite")
        let reconciliation = outbox.reconcileAttachmentStages(
            sessionID: "policy", to: ownershipStore)
        expect(reconciliation.succeeded && !outbox.attachmentOwnershipUnverified,
               "a verified stage read clears only the attachment-ownership fact")
        expect(outbox.storageHealth == .degraded(reason: "diskWrite") &&
               !outbox.hasUnresolvedDelivery && outbox.blocksNetworkMutation,
               "verified attachment ownership cannot erase an unrelated disk safety limit")

        let unreadableRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("HermesUnreadableStages-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: unreadableRoot) }
        try! Data("not a directory".utf8).write(to: unreadableRoot)
        let unreadableFiles = LocalDataFileStore(
            instanceID: "unreadable-stages", accountScope: "account",
            sessionID: "policy", rootDirectory: unreadableRoot)
        let unreadableStore = ChatDraftStore(
            instanceID: "unreadable-stages", accountScope: "account",
            sessionID: "policy", fileStore: unreadableFiles)
        var unreadableOutbox = MessageOutbox()
        let unreadable = unreadableOutbox.reconcileAttachmentStages(
            sessionID: "policy", to: unreadableStore, releasedTurnIDs: ["released"])
        expect(!unreadable.succeeded && unreadableOutbox.stageInspectionFailed &&
               unreadableOutbox.stageCleanupFailed && !unreadableOutbox.hasUnresolvedDelivery,
               "a failed stage inspection retains released ownership as an attachment issue")
        try! FileManager.default.removeItem(at: unreadableRoot)
        try! FileManager.default.createDirectory(at: unreadableRoot, withIntermediateDirectories: true)
        let repaired = unreadableOutbox.reconcileAttachmentStages(
            sessionID: "policy", to: unreadableStore)
        expect(repaired.succeeded && !unreadableOutbox.stageInspectionFailed &&
               !unreadableOutbox.stageCleanupFailed,
               "a verified retry removes an empty released stage without changing reply status")
        print("OUTBOX_DELIVERY_POLICY_PASS \(checks) checks")
    }

    @MainActor static func outboxAttachmentReceiptTests() async throws {
        let sessionID = "outbox-receipts"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let failReceiptWrite = root.appendingPathComponent("reject-file-receipt")
        let files = LocalDataFileStore(instanceID: "receipts", accountScope: "account",
            sessionID: sessionID, rootDirectory: root, destinationReadBackVerifier: { url, data in
                if url.lastPathComponent.hasPrefix("outbox-attachment-"),
                   FileManager.default.fileExists(atPath: failReceiptWrite.path) { return false }
                return (try? Data(contentsOf: url)) == data
            })
        let store = ChatDraftStore(instanceID: "receipts", accountScope: "account",
            sessionID: sessionID, fileStore: files)
        let service = DeliveryPolicyService()
        let model = NativeChatModel(sessionID: sessionID, api: service, draftStore: store)
        model.readOnly = true
        var filesToSend = AttachmentBatch(sessionID: sessionID)
        let body = Data("original attachment bytes".utf8)
        _ = try filesToSend.append(name: "a.txt", mime: "text/plain", data: body)
        let batch = filesToSend.persistedValue
        let encodedDraft = try JSONEncoder().encode(batch)
        precondition(store.saveAttachmentDraft(encodedDraft).succeeded)
        let accepted = await model.acceptMessage(localAttachments: batch)
        precondition(accepted && model.queuedTurns.count == 1 && service.uploaded.isEmpty)
        let row = model.queuedTurns[0]
        let originalStage = store.loadOutboxAttachment(turnID: row.id).value

        model.readOnly = false
        service.holdUpload = true
        let oldAttempt = Task { await model.flushQueuedIfNeeded(expectedTurnID: row.id) }
        await withCheckedContinuation { service.uploadStarted = $0 }
        model.disconnect()
        model.suspended = false
        service.holdUpload = false
        service.heldUpload?.resume()
        service.heldUpload = nil
        let cancelled = await oldAttempt.value
        precondition(!cancelled && service.posts.isEmpty && service.uploaded == [body] &&
            model.queuedTurns.first == row && store.loadOutboxAttachment(turnID: row.id).value == originalStage,
            "a noncooperative upload completing after disconnect must leave the exact queue and stage unchanged")
        service.uploaded.removeAll()

        try Data().write(to: failReceiptWrite)
        let first = await model.flushQueuedIfNeeded(expectedTurnID: row.id)
        precondition(!first && service.posts.isEmpty && service.uploaded == [body] &&
            model.queuedTurns.first == row && store.loadOutboxAttachment(turnID: row.id).value == originalStage,
            "failed receipt persistence must retain the original staged bytes and prevent the chat POST")

        try FileManager.default.removeItem(at: failReceiptWrite)
        let retry = await model.flushQueuedIfNeeded(expectedTurnID: row.id)
        let expected = ChatAttachmentPayload(name: "a.txt", path: "/files/a.txt",
            mime: "text/plain", size: body.count, isImage: false)
        precondition(retry && service.posts == [[expected]] && service.uploaded == [body] &&
            store.loadOutboxAttachment(turnID: row.id).value == nil,
            "retry must persist the exact successful file receipt, then submit it once without uploading again")
        model.disconnect()
        print("OUTBOX_ATTACHMENT_RECEIPT_PASS write failure preserves scoped bytes and rolls forward without re-upload")
    }

    @MainActor static func outboxSubmissionBoundaryTests() async throws {
        var failedWriteOutbox = MessageOutbox()
        let failedSteer = ChatQueuedTurn(
            id: "failed-steer", text: "steer", attachments: [],
            composerText: "steer", origin: .userInput,
            automaticAfterStreamID: "stream-a", delivery: .submitting,
            admittedAt: 1, steerRunID: "run-a")
        let unrelatedSubmission = ChatQueuedTurn(
            id: "unrelated-submission", text: "other", attachments: [],
            composerText: "other", origin: .userInput,
            automaticAfterStreamID: "stream-b", delivery: .submitting,
            admittedAt: 2)
        precondition(failedWriteOutbox.commit(
            [failedSteer, unrelatedSubmission], to: nil).succeeded)
        failedWriteOutbox.failClosedAfterPersistenceFailure(id: failedSteer.id)
        precondition(failedWriteOutbox.entries[0].delivery == .uncertain &&
            failedWriteOutbox.entries[0].automaticAfterStreamID == nil &&
            failedWriteOutbox.entries[1] == unrelatedSubmission,
            "a failed steer write fails closed only its exact Outbox row")

        var restoredOutbox = MessageOutbox()
        let reservedWaiting = ChatQueuedTurn(
            id: "restored-waiting-reservation", text: "waiting reservation",
            attachments: [], composerText: "waiting reservation",
            origin: .userInput, automaticAfterStreamID: "old-stream",
            delivery: .waiting, historyEnd: 4, knownIDs: ["known"],
            submittedAt: 10, submissionKey: RunSubmissionIdentity.make(),
            admittedAt: 9)
        let interruptedSubmitting = ChatQueuedTurn(
            id: "restored-submitting", text: "interrupted submitting",
            attachments: [], composerText: "interrupted submitting",
            origin: .userInput, automaticAfterStreamID: "old-stream",
            delivery: .submitting, historyEnd: 5, knownIDs: ["known"],
            submittedAt: 11, submissionKey: RunSubmissionIdentity.make(),
            admittedAt: 9)
        let legacyWaiting = ChatQueuedTurn(
            id: "restored-legacy", text: "legacy waiting",
            attachments: [], composerText: "legacy waiting",
            origin: .userInput, automaticAfterStreamID: "old-stream")
        restoredOutbox.restore([legacyWaiting, interruptedSubmitting, reservedWaiting])
        precondition(restoredOutbox.entries.map(\.id) == [
            "restored-submitting", "restored-waiting-reservation", "restored-legacy"
        ], "restored unresolved reservations are published ahead of ordinary queue work")
        precondition(restoredOutbox.entries[0].delivery == .uncertain &&
            restoredOutbox.entries[0].automaticAfterStreamID == nil &&
            restoredOutbox.entries[1].delivery == .uncertain &&
            restoredOutbox.entries[1].automaticAfterStreamID == nil,
            "both interrupted submission shapes fail closed as uncertain")
        precondition(restoredOutbox.entries[2] == legacyWaiting &&
            restoredOutbox.entries[2].admission == .legacyRestored &&
            restoredOutbox.requiresRecoveryPauseAfterRestore,
            "old waiting records remain readable but require explicit admission and recovery pause")

        let sessionID = "submission-boundary"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let rejectPending = root.appendingPathComponent("reject-pending")
        let files = LocalDataFileStore(instanceID: "boundary", accountScope: "account",
            sessionID: sessionID, rootDirectory: root, destinationReadBackVerifier: { url, data in
                if url.lastPathComponent.hasPrefix("pending-"),
                   FileManager.default.fileExists(atPath: rejectPending.path) { return false }
                return (try? Data(contentsOf: url)) == data
            })
        let store = ChatDraftStore(instanceID: "boundary", accountScope: "account",
            sessionID: sessionID, fileStore: files)
        let service = DeliveryPolicyService()
        service.carriesIdentity = true
        service.supportsEffort = true
        let model = NativeChatModel(sessionID: sessionID, api: service, draftStore: store)
        model.readOnly = true
        var longHistory = ChatTranscript()
        longHistory.messages = (0..<300).map {
            ChatMessage(id: "boundary-history-\($0)", role: "assistant",
                        content: "Previous history row \($0)")
        }
        model.buffer = longHistory
        model.confirmedHistoryEnd = 900
        model.chooseReasoningEffort("high")
        var batch = AttachmentBatch(sessionID: sessionID)
        let body = Data("recover the exact attachment and key".utf8)
        _ = try batch.append(name: "boundary.txt", mime: "text/plain", data: body)
        let draft = batch.persistedValue
        let encodedDraft = try JSONEncoder().encode(draft)
        precondition(store.saveAttachmentDraft(encodedDraft).succeeded)
        let admitted = await model.acceptMessage(localAttachments: draft)
        precondition(admitted)
        let original = model.queuedTurns[0]
        model.readOnly = false
        // The exact request is already durable in the queue row. PendingSend
        // is now a derived in-memory projection, so a rejected legacy pending
        // file cannot abort a POST whose authoritative reservation succeeded.
        try Data().write(to: rejectPending)
        let firstDispatch = await model.flushQueuedIfNeeded(expectedTurnID: original.id)
        precondition(firstDispatch)
        guard let reserved = model.queuedTurns.first else {
            preconditionFailure("missing reserved queue row")
        }
        guard let retainedPending = model.pendingSend else {
            preconditionFailure("missing retained PendingSend")
        }
        let expected = ChatAttachmentPayload(name: "boundary.txt", path: "/files/boundary.txt",
            mime: "text/plain", size: body.count, isImage: false)
        precondition(service.posts.count == 1 &&
            service.uploaded == [body] &&
            retainedPending.queuedTurnID == original.id &&
            retainedPending.submissionKey == reserved.submissionKey &&
            retainedPending.createdAt == reserved.submittedAt &&
            retainedPending.historyEnd == 900 &&
            retainedPending.knownIDs.count == ChatQueuedTurn.maximumKnownIDs &&
            retainedPending.knownIDs == reserved.knownIDs &&
            retainedPending.origin == original.origin &&
            retainedPending.reasoningEffort == "high" &&
            reserved.submittedAt != nil &&
            reserved.submissionKey != nil &&
            reserved.attachments == [expected] &&
            reserved.stagedAttachments.isEmpty &&
            store.loadOutboxAttachment(turnID: original.id).value == nil,
            "the queue owns the exact attachment receipt and request while the legacy pending projection stays memory-only")
        let persistedQueue = MessageOutbox.restore(from: store).entries
        precondition(persistedQueue?.first?.submittedAt != nil &&
            persistedQueue?.first?.submissionKey != nil)
        model.disconnect()

        let reopened = NativeChatModel(sessionID: sessionID, api: service, draftStore: store)
        await reopened.load()
        guard let recovered = reopened.pendingSend else { preconditionFailure("missing restored PendingSend") }
        let recoveredReservation = reopened.queuedTurns.first
        precondition(recovered.queuedTurnID == original.id,
            "cold recovery preserves the exact queued turn identity")
        precondition(recovered.id == original.localMessageID,
            "cold recovery preserves the exact local message identity")
        precondition(recovered.submissionKey == recoveredReservation?.submissionKey &&
            recovered.submissionKey == reserved.submissionKey,
            "cold recovery preserves the exact submission key")
        precondition(recovered.text == reserved.text &&
            recovered.attachments == reserved.attachments &&
            recovered.composerText == reserved.composerText,
            "cold recovery preserves the exact request content and attachments")
        precondition(recovered.historyEnd == reserved.historyEnd,
            "cold recovery preserves the exact history boundary " +
                "recovered=\(String(describing: recovered.historyEnd)) " +
                "reserved=\(String(describing: reserved.historyEnd))")
        precondition(recovered.historyEnd == 900 &&
            recovered.knownIDs.count == ChatQueuedTurn.maximumKnownIDs,
            "cold recovery preserves the bounded long-history evidence")
        precondition(recovered.knownIDs == reserved.knownIDs,
            "cold recovery preserves the exact known IDs " +
                "recovered=\(recovered.knownIDs.sorted()) reserved=\(reserved.knownIDs.sorted())")
        precondition(recovered.origin == reserved.origin &&
            recovered.reasoningEffort == "high" &&
            recovered.queuedTurnID == reserved.id,
            "cold recovery preserves the request owner and admitted options")
        precondition(reserved.submittedAt.map {
            abs(recovered.createdAt - $0) <= 0.000_001
        } == true,
            "cold recovery preserves the submission timestamp within JSON epoch precision " +
                "recovered=\(recovered.createdAt) reserved=\(String(describing: reserved.submittedAt))")
        let replay = await reopened.flushQueuedIfNeeded(expectedTurnID: original.id)
        precondition(reopened.queuedTurns.first?.delivery == .uncertain &&
            reopened.queuedTurns.first?.attachments == reserved.attachments &&
            store.loadOutboxAttachment(turnID: original.id).value == nil &&
            !replay && service.posts.count == 1,
            "reconstruction preserves the exact uploaded request and never auto-replays the original POST")
        reopened.disconnect()
        print("OUTBOX_SUBMISSION_BOUNDARY_PASS reservation retains durable bytes and exact key across cold recovery")

        let longSessionID = "long-history-dispatch-boundary"
        let longRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: longRoot) }
        let longFiles = LocalDataFileStore(
            instanceID: "long-history", accountScope: "account",
            sessionID: longSessionID, rootDirectory: longRoot)
        let longStore = ChatDraftStore(
            instanceID: "long-history", accountScope: "account",
            sessionID: longSessionID, fileStore: longFiles)
        let longService = DeliveryPolicyService()
        longService.carriesIdentity = true
        longService.supportsEffort = true
        let longModel = NativeChatModel(
            sessionID: longSessionID, api: longService, draftStore: longStore)
        longModel.readOnly = true
        longModel.buffer = longHistory
        longModel.confirmedHistoryEnd = 777
        longModel.chooseReasoningEffort("high")
        let longAttachment = ChatAttachmentPayload(
            name: "long.txt", path: "/files/long.txt",
            mime: "text/plain", size: 4, isImage: false)
        longModel.draft = "long queued request"
        let admittedLong = await longModel.acceptMessage(attachments: [longAttachment])
        precondition(admittedLong)
        guard let admittedLongTurn = longModel.queuedTurns.first else {
            preconditionFailure("missing long-history queue admission")
        }
        let firstKnownIndex = 300 - ChatQueuedTurn.maximumKnownIDs
        let expectedKnownIDs = Set((firstKnownIndex..<300)
            .map { "boundary-history-\($0)" })
        precondition(admittedLongTurn.historyEnd == 777 &&
            admittedLongTurn.knownIDs == expectedKnownIDs &&
            admittedLongTurn.stagedAttachments.isEmpty,
            "local admission immediately owns the bounded pre-POST history evidence")
        longModel.readOnly = false

        var observedQueue: ChatQueuedTurn?
        var observedPending: NativeChatModel.PendingSend?
        var postsBeforeHook = -1
        longService.beforeStart = {
            postsBeforeHook = longService.posts.count
            observedQueue = MessageOutbox.restore(from: longStore).entries?.first
            observedPending = longStore.loadPending().value.flatMap {
                try? JSONDecoder().decode(NativeChatModel.PendingSend.self, from: $0)
            }
        }
        let longSent = await longModel.flushQueuedIfNeeded(expectedTurnID: admittedLongTurn.id)
        guard let reservedLongTurn = observedQueue,
              let reservedLongPending = observedPending else {
            preconditionFailure("the POST hook must observe the durable queue and PendingSend")
        }
        let expectedLongKey = reservedLongPending.submissionKey
        precondition(longSent && postsBeforeHook == 0,
            "the queue reservation and exact PendingSend are durable before the only POST")
        precondition(reservedLongTurn.id == admittedLongTurn.id &&
            reservedLongTurn.delivery == .submitting,
            "the durable queue row preserves admission and in-flight delivery state")
        precondition(reservedLongTurn.historyEnd == 777 &&
            reservedLongTurn.knownIDs.count == ChatQueuedTurn.maximumKnownIDs &&
            reservedLongTurn.knownIDs == expectedKnownIDs,
            "the durable queue row preserves the exact bounded history boundary")
        precondition(reservedLongTurn.submittedAt.map {
            abs($0 - reservedLongPending.createdAt) <= 0.000_001
        } == true,
            "the queue and PendingSend share one submission timestamp within JSON epoch precision " +
                "queue=\(String(describing: reservedLongTurn.submittedAt)) " +
                "pending=\(reservedLongPending.createdAt)")
        precondition(reservedLongTurn.submissionKey == expectedLongKey &&
            reservedLongTurn.text == "long queued request" &&
            reservedLongTurn.composerText == "long queued request",
            "the durable queue row preserves the exact key, text and composer copy")
        precondition(reservedLongTurn.attachments == [longAttachment] &&
            reservedLongTurn.origin == .userInput &&
            reservedLongTurn.admittedReasoningEffort == "high",
            "the durable queue row preserves the exact attachment and admitted options")
        precondition(reservedLongPending.id == admittedLongTurn.localMessageID &&
            reservedLongPending.queuedTurnID == admittedLongTurn.id &&
            reservedLongPending.historyEnd == reservedLongTurn.historyEnd &&
            reservedLongPending.knownIDs == reservedLongTurn.knownIDs &&
            reservedLongTurn.submittedAt.map {
                abs($0 - reservedLongPending.createdAt) <= 0.000_001
            } == true &&
            reservedLongPending.submissionKey == expectedLongKey &&
            reservedLongPending.text == reservedLongTurn.text &&
            reservedLongPending.attachments == reservedLongTurn.attachments &&
            reservedLongPending.composerText == reservedLongTurn.composerText &&
            reservedLongPending.origin == reservedLongTurn.origin &&
            reservedLongPending.reasoningEffort == "high",
            "PendingSend copies the reservation, including one JSON-precision timestamp, " +
                "instead of resampling mutable history")
        precondition(longService.startRequests.count == 1 &&
            longService.startRequests[0].text == reservedLongPending.text &&
            longService.startRequests[0].attachments == reservedLongPending.attachments &&
            longService.startRequests[0].reasoningEffort == reservedLongPending.reasoningEffort &&
            longService.startRequests[0].submissionKey == expectedLongKey,
            "the network request is built from the exact PendingSend")
        guard let acceptedLongReceipt = longStore.loadActiveRun().value.flatMap({
            try? JSONDecoder().decode(ActiveTurnRecovery.self, from: $0)
        }) else { preconditionFailure("missing accepted receipt after the POST") }
        precondition(longModel.queuedTurns.isEmpty && longModel.pendingSend == nil &&
            acceptedLongReceipt.queuedTurnID == admittedLongTurn.id &&
            acceptedLongReceipt.historyEnd == 777 &&
            acceptedLongReceipt.knownIDs == expectedKnownIDs &&
            acceptedLongReceipt.submissionKey == expectedLongKey &&
            acceptedLongReceipt.text == reservedLongPending.text &&
            acceptedLongReceipt.attachmentPaths == Set([longAttachment.path]),
            "accepted receipt preserves the same bounded boundary, key and request")
        longModel.disconnect()
        print("OUTBOX_LONG_HISTORY_RESERVATION_PASS queue, PendingSend, POST and accepted receipt share one bounded boundary")

        let keyOnlySessionID = "key-only-recovery"
        let keyOnlyRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: keyOnlyRoot) }
        let keyOnlyFiles = LocalDataFileStore(
            instanceID: "key-only", accountScope: "account",
            sessionID: keyOnlySessionID, rootDirectory: keyOnlyRoot)
        let keyOnlyStore = ChatDraftStore(
            instanceID: "key-only", accountScope: "account",
            sessionID: keyOnlySessionID, fileStore: keyOnlyFiles)
        let key = RunSubmissionIdentity.make()
        let keyOnlyPayload = ChatAttachmentPayload(
            name: "key-only.txt", path: "/files/key-only.txt",
            mime: "text/plain", size: body.count, isImage: false)
        let keyOnlyTurn = ChatQueuedTurn(
            id: "keyed-without-boundary", text: "recover from the durable key",
            attachments: [keyOnlyPayload],
            composerText: "recover from the durable key", origin: .userInput,
            automaticAfterStreamID: nil, delivery: .uncertain,
            historyEnd: nil, knownIDs: [], submittedAt: 42,
            submissionKey: key, admittedAt: 41)
        precondition(MessageOutbox.persist([keyOnlyTurn], to: keyOnlyStore).succeeded)

        let keyOnlyService = DeliveryPolicyService()
        let keyOnlyModel = NativeChatModel(
            sessionID: keyOnlySessionID, api: keyOnlyService, draftStore: keyOnlyStore)
        await keyOnlyModel.load()
        guard let keyOnlyPending = keyOnlyModel.pendingSend else {
            preconditionFailure("a durable key must rebuild PendingSend without a history boundary")
        }
        precondition(keyOnlyPending.id == keyOnlyTurn.localMessageID &&
            keyOnlyPending.queuedTurnID == keyOnlyTurn.id &&
            keyOnlyPending.submissionKey == key &&
            keyOnlyPending.text == keyOnlyTurn.text &&
            keyOnlyPending.attachments == keyOnlyTurn.attachments &&
            keyOnlyPending.composerText == keyOnlyTurn.composerText &&
            keyOnlyPending.historyEnd == nil &&
            keyOnlyPending.knownIDs.isEmpty &&
            keyOnlyTurn.submittedAt == 42 &&
            keyOnlyPending.createdAt == 42,
            "key-only recovery preserves the entire reserved request")
        let persistedKeyOnly = keyOnlyStore.loadPending()
        precondition(persistedKeyOnly.result.succeeded &&
            persistedKeyOnly.value.flatMap {
                try? JSONDecoder().decode(NativeChatModel.PendingSend.self, from: $0)
            } == keyOnlyPending,
            "key-only recovery persists the reconstructed PendingSend before dispatch")
        let keyOnlyReplay = await keyOnlyModel.flushQueuedIfNeeded(
            expectedTurnID: keyOnlyTurn.id)
        precondition(!keyOnlyReplay &&
            keyOnlyService.posts.isEmpty &&
            keyOnlyModel.queuedTurns.first?.delivery == .uncertain,
            "key-only recovery remains fail-closed without an automatic POST")
        keyOnlyModel.disconnect()
        print("OUTBOX_KEY_ONLY_RECOVERY_PASS durable submission key rebuilds an exact fail-closed PendingSend")
    }

    @MainActor static func acceptedRetirementBoundaryTests() async throws {
        let sessionID = "accepted-retirement"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let failQueueWrite = root.appendingPathComponent("fail-queue-write")
        let files = LocalDataFileStore(instanceID: "retirement", accountScope: "account",
            sessionID: sessionID, rootDirectory: root, destinationReadBackVerifier: { url, data in
                if url.lastPathComponent.hasPrefix("queue-"),
                   FileManager.default.fileExists(atPath: failQueueWrite.path) { return false }
                return (try? Data(contentsOf: url)) == data
            })
        let store = ChatDraftStore(instanceID: "retirement", accountScope: "account",
            sessionID: sessionID, fileStore: files)
        let key = RunSubmissionIdentity.make()
        let turn = ChatQueuedTurn(id: "accepted-row", text: "keep the accepted message",
            attachments: [ChatAttachmentPayload(name: "a.txt", path: "/files/a.txt",
                mime: "text/plain", size: 1, isImage: false)], composerText: "keep the accepted message",
            origin: .userInput, automaticAfterStreamID: nil, delivery: .submitting,
            historyEnd: 0, knownIDs: [], submittedAt: 1, submissionKey: key, admittedAt: 1)
        let follower = ChatQueuedTurn(id: "follower-row", text: "keep the waiting follower",
            attachments: [], composerText: "keep the waiting follower",
            origin: .userInput, automaticAfterStreamID: nil, delivery: .waiting,
            admittedAt: 2)
        precondition(MessageOutbox.persist([turn, follower], to: store).succeeded)
        let pending = NativeChatModel.PendingSend(id: turn.localMessageID, text: turn.text,
            attachments: turn.attachments, composerText: turn.composerText, historyEnd: 0,
            knownIDs: [], createdAt: 1, origin: .userInput, queuedTurnID: turn.id, submissionKey: key)
        let pendingBytes = try JSONEncoder().encode(pending)
        precondition(store.savePending(pendingBytes).succeeded)
        let receipt = ActiveTurnRecovery(runID: "accepted-run", historyEnd: 0, knownIDs: [],
            text: turn.text, attachmentPaths: Set(turn.attachments.map(\.path)),
            pendingSendID: pending.id, queuedTurnID: turn.id, submissionKey: key, submittedAt: 1)
        let receiptBytes = try JSONEncoder().encode(receipt)
        precondition(store.saveActiveRun(receiptBytes).succeeded)
        try Data().write(to: failQueueWrite)

        let model = NativeChatModel(sessionID: sessionID, api: DeliveryPolicyService(), draftStore: store)
        guard model.queuedTurns.count == 2,
              let restoredTurn = model.queuedTurns.first(where: { $0.id == turn.id }) else {
            preconditionFailure("missing restored accepted queue row")
        }
        precondition(restoredTurn.id == turn.id &&
            restoredTurn.delivery == .uncertain &&
            restoredTurn.submissionKey == key,
            "cold recovery normalizes an in-flight queue row to uncertain")
        precondition(model.queuedTurns == [restoredTurn, follower],
                     "cold recovery keeps the waiting follower behind the uncertain row")
        model.setQueuedTurns([turn, follower])
        precondition(model.queuedTurns == [restoredTurn, follower],
            "a stale submitting snapshot cannot rewrite the recovered in-flight row")
        precondition(!model.settleAcceptedReceipt(receipt) &&
            model.pendingSend == pending &&
            model.queuedTurns == [restoredTurn, follower] &&
            model.activeTurnRecovery == receipt &&
            model.queueAutomaticDispatchPaused &&
            model.outboxStorageHealth != .ok,
            "a failed queue retirement preserves every exact transaction record and pauses dispatch")
        let failedPending = store.loadPending().value.flatMap {
            try? JSONDecoder().decode(NativeChatModel.PendingSend.self, from: $0)
        }
        let failedReceipt = store.loadActiveRun().value.flatMap {
            try? JSONDecoder().decode(ActiveTurnRecovery.self, from: $0)
        }
        let failedQueue = store.loadQueued().flatMap(ChatSendQueueCodec.decode)
        precondition(failedPending == pending && failedReceipt == receipt &&
            failedQueue == [turn, follower],
            "a failed queue retirement leaves the exact durable transaction unchanged")
        model.disconnect()

        let restored = NativeChatModel(sessionID: sessionID, api: DeliveryPolicyService(), draftStore: store)
        precondition(restored.activeTurnRecovery == receipt &&
            restored.pendingSend == pending &&
            restored.queuedTurns == [restoredTurn, follower] &&
            restored.queueAutomaticDispatchPaused,
            "cold recovery restores pending, accepted Run and normalized queue evidence")
        try FileManager.default.removeItem(at: failQueueWrite)
        var settledFollower = follower
        settledFollower.automaticAfterStreamID = receipt.runID
        precondition(restored.settleAcceptedReceipt(receipt) &&
            restored.queuedTurns == [settledFollower] &&
            restored.pendingSend == nil &&
            restored.activeTurnRecovery == receipt,
            "retry retires only the queue and pending evidence while retaining the accepted Run")
        precondition(store.loadPending().value == nil &&
            store.loadActiveRun().value.flatMap {
                try? JSONDecoder().decode(ActiveTurnRecovery.self, from: $0)
            } == receipt &&
            store.loadQueued().flatMap(ChatSendQueueCodec.decode) == [settledFollower],
            "the accepted receipt remains durable until terminal archive retirement")
        restored.disconnect()

        let restarted = NativeChatModel(sessionID: sessionID, api: DeliveryPolicyService(),
            draftStore: store)
        precondition(restarted.queuedTurns == [settledFollower] &&
            restarted.pendingSend == nil &&
            restarted.activeTurnRecovery == receipt,
            "restart retains the settled follower and its exact accepted Run receipt")
        precondition(restarted.clearAcceptedTurnRecovery() &&
            restarted.activeTurnRecovery == nil &&
            store.loadActiveRun().value == nil,
            "terminal retirement owns the final accepted-receipt removal")
        restarted.disconnect()
        print("OUTBOX_ACCEPTED_RETIREMENT_PASS failed queue retirement preserves exact transaction evidence for restart")
    }

    @MainActor static func uncertainDeletionBoundaryTests() async throws {
        try await uncertainDeletionBoundaryTest(bulk: false)
        try await uncertainDeletionBoundaryTest(bulk: true)
        try await uncertainPendingDeletionFailureTest()
        print("OUTBOX_UNCERTAIN_DELETION_PASS single and bulk removal retire matching pre-POST evidence without replay")
    }

    @MainActor private static func uncertainDeletionBoundaryTest(bulk: Bool) async throws {
        let suffix = bulk ? "bulk" : "single"
        let sessionID = "uncertain-deletion-\(suffix)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = LocalDataFileStore(
            instanceID: "uncertain-deletion-\(suffix)", accountScope: "account",
            sessionID: sessionID, rootDirectory: root)
        let store = ChatDraftStore(
            instanceID: "uncertain-deletion-\(suffix)", accountScope: "account",
            sessionID: sessionID, fileStore: files)
        let key = RunSubmissionIdentity.make()
        let turn = ChatQueuedTurn(
            id: "uncertain-row-\(suffix)", text: "possibly delivered \(suffix)",
            attachments: [], composerText: "possibly delivered \(suffix)",
            origin: .userInput, automaticAfterStreamID: nil, delivery: .submitting,
            historyEnd: 0, knownIDs: [], submittedAt: 1,
            submissionKey: key, admittedAt: 1)
        precondition(MessageOutbox.persist([turn], to: store).succeeded)
        let pending = NativeChatModel.PendingSend(
            id: turn.localMessageID, text: turn.text, attachments: turn.attachments,
            composerText: turn.composerText, historyEnd: 0, knownIDs: [],
            createdAt: 1, origin: .userInput, queuedTurnID: turn.id,
            submissionKey: key)
        let pendingData = try JSONEncoder().encode(pending)
        precondition(store.savePending(pendingData).succeeded)

        let originalService = DeliveryPolicyService()
        let model = NativeChatModel(
            sessionID: sessionID, api: originalService, draftStore: store)
        await model.load()
        guard let restored = model.queuedTurns.first else {
            preconditionFailure("missing restored uncertain queue row")
        }
        precondition(model.queuedTurns == [restored] &&
            restored.delivery == .uncertain &&
            restored.submissionKey == key &&
            model.pendingSend == pending &&
            model.activeTurnRecovery == nil &&
            model.queueRecoveryPaused &&
            !model.canSend,
            "cold recovery must fail closed with uncertain queue and exact pre-POST evidence")

        model.setQueuedTurns([turn])
        precondition(model.queuedTurns == [restored] &&
            model.pendingSend == pending &&
            !model.canSend,
            "a stale submitting snapshot cannot overwrite recovered uncertain evidence")
        precondition(originalService.startRequests.isEmpty,
                     "restoring an uncertain POST must never replay it")

        if bulk {
            model.setQueuedTurns([])
        } else {
            model.removeQueuedTurn(id: restored.id)
        }
        precondition(model.queuedTurns.isEmpty &&
            model.pendingSend == nil &&
            model.submissionDisposition == .none &&
            model.queueClearRefusal == nil &&
            !model.buffer.messages.contains(where: { $0.id == pending.id }) &&
            store.loadPending().value == nil &&
            store.loadQueued() == nil,
            "explicit removal must retire the matching local PendingSend and placeholder atomically")
        precondition(originalService.startRequests.isEmpty,
                     "deleting the uncertain local evidence must not send the old POST")
        model.disconnect()

        let restartedService = DeliveryPolicyService()
        let restarted = NativeChatModel(
            sessionID: sessionID, api: restartedService, draftStore: store)
        await restarted.load()
        precondition(restarted.queuedTurns.isEmpty,
                     "restart keeps the explicitly removed queue retired")
        precondition(restarted.pendingSend == nil,
                     "restart keeps the explicitly removed pending evidence retired")
        precondition(restarted.activeTurnRecovery == nil,
                     "restart keeps the explicitly removed accepted receipt retired")
        precondition(!restarted.queueRecoveryPaused,
                     "restart retires the local recovery pause after exact evidence removal")
        precondition(!restarted.historyFresh,
                     "restart does not invent fresh remote history")
        precondition(restarted.canSend,
                     "a failed content read cannot lock a locally proven writable session")
        precondition(restarted.canAcceptMessage,
                     "message acceptance remains independent of history availability")
        restarted.draft = "next safe \(suffix)"
        let admitted = await restarted.acceptMessage()
        precondition(admitted)
        try await ModelTests.eventually {
            restartedService.startRequests.map(\.text) == ["next safe \(suffix)"]
        }
        precondition(originalService.startRequests.isEmpty,
                     "the deleted POST remains retired while a new message sends normally")
        restarted.disconnect()
    }

    @MainActor private static func uncertainPendingDeletionFailureTest() async throws {
        let sessionID = "uncertain-pending-delete-failure"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let failPendingReadBack = root.appendingPathComponent("fail-pending-read-back")
        let files = LocalDataFileStore(
            instanceID: sessionID, accountScope: "account", sessionID: sessionID,
            rootDirectory: root, destinationReadBackVerifier: { url, data in
                return (try? Data(contentsOf: url)) == data
            }, destinationRemoveVerifier: { url in
                if url.lastPathComponent.hasPrefix("pending-"),
                   FileManager.default.fileExists(atPath: failPendingReadBack.path) {
                    return false
                }
                return true
            })
        let store = ChatDraftStore(
            instanceID: sessionID, accountScope: "account",
            sessionID: sessionID, fileStore: files)
        let key = RunSubmissionIdentity.make()
        let turn = ChatQueuedTurn(
            id: "uncertain-delete-failure-row", text: "possible POST evidence",
            attachments: [], composerText: "possible POST evidence",
            origin: .userInput, automaticAfterStreamID: nil, delivery: .submitting,
            historyEnd: 0, knownIDs: [], submittedAt: 1,
            submissionKey: key, admittedAt: 1)
        precondition(MessageOutbox.persist([turn], to: store).succeeded)
        let pending = NativeChatModel.PendingSend(
            id: turn.localMessageID, text: turn.text, attachments: turn.attachments,
            composerText: turn.composerText, historyEnd: 0, knownIDs: [],
            createdAt: 1, origin: .userInput, queuedTurnID: turn.id,
            submissionKey: key)
        let pendingData = try JSONEncoder().encode(pending)
        precondition(store.savePending(pendingData).succeeded)

        let originalService = DeliveryPolicyService()
        let model = NativeChatModel(
            sessionID: sessionID, api: originalService, draftStore: store)
        await model.load()
        guard let restored = model.queuedTurns.first else {
            preconditionFailure("missing restored uncertain queue row")
        }
        precondition(restored.delivery == .uncertain &&
            model.pendingSend == pending && model.queueRecoveryPaused && !model.canSend,
            "the deletion-failure fixture starts from exact uncertain evidence")

        try Data().write(to: failPendingReadBack)
        model.removeQueuedTurn(id: restored.id)
        precondition(model.queuedTurns.isEmpty &&
            model.pendingSend == pending &&
            !model.canSend &&
            model.outboxStorageHealth != .ok &&
            store.loadQueued() == nil &&
            store.loadPending().value.flatMap {
                try? JSONDecoder().decode(NativeChatModel.PendingSend.self, from: $0)
            } == pending,
            "failed PendingSend deletion keeps the exact evidence and blocks automatic send")
        precondition(model.queueRecoveryPaused || model.pendingSend != nil,
                     "failed PendingSend deletion cannot clear the recovery constraint")
        precondition(originalService.startRequests.isEmpty,
                     "a failed local evidence deletion must not replay the old POST")
        model.disconnect()

        let restartedService = DeliveryPolicyService()
        let restarted = NativeChatModel(
            sessionID: sessionID, api: restartedService, draftStore: store)
        await restarted.load()
        precondition(restarted.queuedTurns.isEmpty &&
            restarted.pendingSend == pending &&
            restarted.queueRecoveryPaused &&
            !restarted.canSend &&
            restarted.canAcceptMessage,
            "restart retains the failed deletion and never grants automatic replay")
        restarted.draft = "accepted while prior evidence remains"
        let admitted = await restarted.acceptMessage()
        precondition(admitted && restartedService.startRequests.isEmpty,
                     "local acceptance remains available while the prior POST stays unresolved")
        precondition(originalService.startRequests.isEmpty,
                     "neither runtime may replay the unresolved original POST")
        restarted.disconnect()
    }

    @MainActor static func outboxAttachmentAcceptanceTests() async throws {
        try await outboxEightAttachmentRestartTests()
        try await outboxDraftTransferFailureTests()
        try await outboxPartialReceiptFailureTests()
    }

    @MainActor private static func outboxEightAttachmentRestartTests() async throws {
        let fixture = try await OutboxAttachmentFixture(
            sessionID: "outbox-eight", itemCount: 8, rejectStageRemoval: true)
        defer { fixture.removeRoot() }
        precondition(fixture.store.loadOutboxAttachment(turnID: fixture.turnID).value != nil,
                     "missing original attachment stage")

        let first = OutboxAttachmentModel(sessionID: fixture.sessionID,
            store: fixture.store, service: fixture.service)
        let sent = await first.model.flushQueuedIfNeeded(expectedTurnID: fixture.turnID)
        precondition(sent && fixture.service.posts == [fixture.expectedPayloads],
                     "all eight attachments must reach one chat POST in their original order")
        guard let stageBytes = try? Data(contentsOf: fixture.removalSnapshotURL) else {
            preconditionFailure("missing stage snapshot at the rejected removal boundary")
        }
        let loaded = fixture.store.loadOutboxAttachment(turnID: fixture.turnID)
        precondition(loaded.result.succeeded && loaded.value == stageBytes &&
            first.model.stageCleanupFailed,
            "a rejected removal preserves the exact readable stage as explicit cleanup debt")
        precondition(first.model.queuedTurns.isEmpty && first.model.pendingSend == nil &&
            first.model.activeTurnRecovery?.attachmentPaths == Set(fixture.expectedPayloads.map(\.path)),
            "an obsolete stage cannot roll back the durably submitted queue or accepted receipt")
        precondition(first.model.outboxStorageHealth == .ok &&
            first.model.outboxStorageNeedsAttention && first.model.stageCleanupFailed &&
            !first.model.queuePersistenceFailed,
            "owned stage cleanup debt stays visible without retracting durable queue admission")
        first.model.disconnect()

        let recovered = OutboxAttachmentModel(sessionID: fixture.sessionID,
            store: fixture.store, service: fixture.service)
        precondition(recovered.model.queuedTurns.isEmpty && recovered.model.pendingSend == nil &&
            recovered.model.activeTurnRecovery?.attachmentPaths == Set(fixture.expectedPayloads.map(\.path)),
            "cold restart retains the complete accepted attachment payload independently of the stale stage")
        precondition(MessageOutbox.restore(from: fixture.store).entries == nil &&
            fixture.store.loadActiveRun().value != nil)
        precondition(recovered.model.stageCleanupFailed && !recovered.model.queuePersistenceFailed,
            "cold restart must retain the cleanup failure while the stage remains owned")
        let failedRepair = recovered.model.retryQueuePersistence()
        precondition(!failedRepair.succeeded && recovered.model.stageCleanupFailed &&
            !recovered.model.queuePersistenceFailed,
            "a retry must not report success while attachment ownership is still unverifiable")
        let blockedRetry = await recovered.model.flushQueuedIfNeeded(expectedTurnID: fixture.turnID)
        precondition(!blockedRetry && fixture.service.posts.count == 1,
                     "recovery must not issue a duplicate chat POST while the accepted receipt is unresolved")
        recovered.model.disconnect()
        let restarted = OutboxAttachmentModel(sessionID: fixture.sessionID,
            store: fixture.store, service: fixture.service)
        precondition(restarted.model.stageCleanupFailed && !restarted.model.queuePersistenceFailed,
            "the restart must retain cleanup debt until the exact stale stage is removed")
        try FileManager.default.removeItem(
            at: fixture.root.appendingPathComponent("reject-stage-removal"))
        precondition(restarted.model.stageCleanupFailed && !restarted.model.queuePersistenceFailed,
            "cleanup debt remains until the exact stale stage can be removed")
        precondition(restarted.model.retryQueuePersistence().succeeded &&
            !restarted.model.stageCleanupFailed,
            "the recovered model reconstructs exact accepted ownership before deleting the stage")
        precondition(fixture.store.loadOutboxAttachment(turnID: fixture.turnID).value == nil &&
            fixture.service.posts.count == 1,
            "local stage cleanup retries never repeat an accepted attachment upload or chat POST")
        restarted.model.disconnect()
        print("OUTBOX_EIGHT_ATTACHMENT_PASS failed stage cleanup survives cold restart without payload loss or duplicate POST")
    }

    @MainActor private static func outboxDraftTransferFailureTests() async throws {
        let sessionID = "outbox-draft-transfer"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let failDraftRemoval = root.appendingPathComponent("reject-attachment-draft-delete")
        let files = LocalDataFileStore(instanceID: "outbox-draft-transfer", accountScope: "account",
            sessionID: sessionID, rootDirectory: root, destinationRemoveVerifier: { url in
                if url.lastPathComponent.hasPrefix("attachments-"),
                   FileManager.default.fileExists(atPath: failDraftRemoval.path) { return false }
                return true
            })
        let store = ChatDraftStore(instanceID: "outbox-draft-transfer", accountScope: "account",
            sessionID: sessionID, fileStore: files)
        var batch = AttachmentBatch(sessionID: sessionID)
        let body = Data("draft body".utf8)
        _ = try batch.append(name: "draft.txt", mime: "text/plain", data: body)
        let draft = batch.persistedValue
        let encodedDraft = try JSONEncoder().encode(draft)
        precondition(store.saveAttachmentDraft(encodedDraft).succeeded)
        let service = DeliveryPolicyService()
        let model = NativeChatModel(sessionID: sessionID, api: service, draftStore: store)
        model.readOnly = true
        try Data().write(to: failDraftRemoval)
        let admitted = await model.acceptMessage(localAttachments: draft)
        precondition(admitted, "a durable Outbox admission is independent of deleting its old draft")
        guard let row = model.queuedTurns.first else { preconditionFailure("missing durable draft admission") }
        let stage = store.loadOutboxAttachment(turnID: row.id).value
        precondition(store.loadAttachmentDraft().value != nil && stage != nil && service.posts.isEmpty,
                     "failed draft deletion retains both durable copies before upload")
        model.readOnly = false
        let blocked = await model.flushQueuedIfNeeded(expectedTurnID: row.id)
        precondition(!blocked &&
            service.uploaded.isEmpty && service.posts.isEmpty &&
            store.loadOutboxAttachment(turnID: row.id).value == stage,
            "upload and chat POST stay blocked while the matching old draft cannot be consumed")

        try FileManager.default.removeItem(at: failDraftRemoval)
        let expected = ChatAttachmentPayload(name: "draft.txt", path: "/files/draft.txt",
            mime: "text/plain", size: body.count, isImage: false)
        let transferred = await model.flushQueuedIfNeeded(expectedTurnID: row.id)
        precondition(transferred &&
            service.uploaded == [body] && service.posts == [[expected]] &&
            store.loadAttachmentDraft().value == nil &&
            store.loadOutboxAttachment(turnID: row.id).value == nil,
            "the retry transfers the old draft before uploading and submits its exact receipt once")
        model.disconnect()
        print("OUTBOX_DRAFT_TRANSFER_PASS failed draft cleanup blocks upload, then retries without losing bytes")
    }

    @MainActor private static func outboxPartialReceiptFailureTests() async throws {
        let fixture = try await OutboxAttachmentFixture(sessionID: "outbox-partial-receipts", itemCount: 3)
        defer { fixture.removeRoot() }
        let failReceiptWrite = fixture.root.appendingPathComponent("reject-second-receipt")
        let files = LocalDataFileStore(instanceID: fixture.sessionID, accountScope: "account",
            sessionID: fixture.sessionID, rootDirectory: fixture.root,
            destinationReadBackVerifier: { url, data in
                if url.lastPathComponent.hasPrefix("outbox-attachment-"),
                   let phase = try? String(contentsOf: failReceiptWrite, encoding: .utf8),
                   let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                   let payload = (envelope["payload"] as? String).flatMap({ encodedPayload in
                       Data(base64Encoded: encodedPayload)
                   }),
                   let stage = try? JSONDecoder().decode(OutboxAttachmentStage.self, from: payload) {
                    let readyCount = stage.batch.items.filter {
                        if case .ready = $0.state { return true }
                        return false
                    }.count
                    if (phase == "first" && readyCount == 1) ||
                        (phase == "second" && readyCount == 2) {
                        return false
                    }
                }
                return (try? Data(contentsOf: url)) == data
            })
        let store = ChatDraftStore(instanceID: fixture.sessionID, accountScope: "account",
            sessionID: fixture.sessionID, fileStore: files)
        let first = OutboxAttachmentModel(sessionID: fixture.sessionID,
            store: store, service: fixture.service)
        try Data("first".utf8).write(to: failReceiptWrite)
        let firstAttempt = await first.model.flushQueuedIfNeeded(expectedTurnID: fixture.turnID)
        precondition(!firstAttempt &&
            fixture.service.uploaded == [fixture.bodies[0]] && fixture.service.posts.isEmpty,
            "the first successful file cannot bypass its durable receipt boundary")
        var stage = try fixture.stage(turnID: fixture.turnID, store: store)
        precondition(stage.batch.items.map(\.id) == fixture.draft.items.map(\.id) &&
            stage.batch.items.allSatisfy { if case .pending = $0.state { return true }; return false } &&
            zip(stage.batch.items, fixture.bodies).allSatisfy { $0.data == $1 },
            "a failed receipt write leaves every original staged body intact")
        let originalStage = store.loadOutboxAttachment(turnID: fixture.turnID).value
        try Data("second".utf8).write(to: failReceiptWrite)
        let secondAttempt = await first.model.flushQueuedIfNeeded(expectedTurnID: fixture.turnID)
        precondition(!secondAttempt &&
            fixture.service.uploaded == [fixture.bodies[0], fixture.bodies[1]] &&
            fixture.service.posts.isEmpty,
            "the runtime receipt avoids repeating the first upload while persisting the second file")
        stage = try fixture.stage(turnID: fixture.turnID, store: store)
        guard case .ready(let uploaded) = stage.batch.items[0].state else {
            preconditionFailure("the first uploaded receipt must survive the second receipt failure")
        }
        precondition(ChatAttachmentPayload(uploaded: uploaded) == fixture.expectedPayloads[0] &&
            stage.batch.items[0].data.isEmpty && stage.batch.items[1].data == fixture.bodies[1] &&
            stage.batch.items[2].data == fixture.bodies[2],
            "partial persistence retains the first receipt and all remaining original bodies")
        precondition(originalStage != store.loadOutboxAttachment(turnID: fixture.turnID).value)
        first.model.disconnect()
        try FileManager.default.removeItem(at: failReceiptWrite)

        let recovered = OutboxAttachmentModel(sessionID: fixture.sessionID,
            store: store, service: fixture.service)
        precondition(recovered.model.queuedTurns.first?.stagedAttachments == fixture.references)
        let delivered = await recovered.model.flushQueuedIfNeeded(expectedTurnID: fixture.turnID)
        precondition(delivered &&
            fixture.service.uploaded == [fixture.bodies[0], fixture.bodies[1],
                fixture.bodies[1], fixture.bodies[2]] &&
            fixture.service.posts == [fixture.expectedPayloads],
            "cold restart reuses the durable first receipt and submits all three files exactly once")
        precondition(store.loadOutboxAttachment(turnID: fixture.turnID).value == nil &&
            store.loadAttachmentDraft().value == nil)
        recovered.model.disconnect()
        print("OUTBOX_PARTIAL_RECEIPTS_PASS partial receipts survive failure and cold restart without reusing completed uploads")
    }

    fileprivate static func fixturePayload(name: String, body: Data) -> ChatAttachmentPayload {
        ChatAttachmentPayload(name: name, path: "/files/" + name, mime: "text/plain",
                              size: body.count, isImage: false)
    }
}

private struct OutboxAttachmentFixture {
    let sessionID: String
    let root: URL
    let store: ChatDraftStore
    let service: DeliveryPolicyService
    let draft: PersistedAttachmentBatch
    let bodies: [Data]
    let files: LocalDataFileStore
    let turnID: String
    let references: [OutboxAttachmentReference]
    let expectedPayloads: [ChatAttachmentPayload]
    let removalSnapshotURL: URL

    @MainActor init(sessionID: String, itemCount: Int,
                    rejectStageRemoval: Bool = false) async throws {
        self.sessionID = sessionID
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let rejectMarker = root.appendingPathComponent("reject-stage-removal")
        let removalSnapshotURL = root.appendingPathComponent("stage-before-rejected-removal")
        self.removalSnapshotURL = removalSnapshotURL
        let files = LocalDataFileStore(instanceID: sessionID, accountScope: "account",
            sessionID: sessionID, rootDirectory: root,
            destinationRemoveVerifier: { url in
                if rejectStageRemoval,
                   url.lastPathComponent.hasPrefix("outbox-attachment-"),
                   FileManager.default.fileExists(atPath: rejectMarker.path) {
                    if !FileManager.default.fileExists(atPath: removalSnapshotURL.path) {
                        if let envelope = (try? JSONSerialization.jsonObject(
                                with: Data(contentsOf: url))) as? [String: Any],
                           let encodedPayload = envelope["payload"] as? String,
                           let payload = Data(base64Encoded: encodedPayload) {
                            try? payload.write(to: removalSnapshotURL, options: .atomic)
                        }
                    }
                    return false
                }
                return true
            })
        self.files = files
        store = ChatDraftStore(instanceID: sessionID, accountScope: "account",
            sessionID: sessionID, fileStore: files)
        service = DeliveryPolicyService()
        var batch = AttachmentBatch(sessionID: sessionID)
        var bodies: [Data] = []
        for index in 0..<itemCount {
            let body = Data("attachment-\(index)-body".utf8)
            _ = try batch.append(name: "file-\(index).txt", mime: "text/plain", data: body)
            bodies.append(body)
        }
        self.bodies = bodies
        draft = batch.persistedValue
        let encodedDraft = try JSONEncoder().encode(draft)
        precondition(store.saveAttachmentDraft(encodedDraft).succeeded)
        let model = NativeChatModel(sessionID: sessionID, api: service, draftStore: store)
        model.readOnly = true
        let admitted = await model.acceptMessage(localAttachments: draft)
        precondition(admitted && service.posts.isEmpty)
        guard let turn = model.queuedTurns.first else { preconditionFailure("missing fixture admission") }
        turnID = turn.id
        references = turn.stagedAttachments
        expectedPayloads = draft.items.map {
            ModelTests.fixturePayload(name: $0.name, body: $0.data)
        }
        model.disconnect()
        if rejectStageRemoval {
            try Data().write(to: rejectMarker)
        }
        precondition(store.loadOutboxAttachment(turnID: turnID).value != nil &&
            store.loadAttachmentDraft().value == nil && service.uploaded.isEmpty,
            "the fixture must admit durable staged bytes before any upload")
    }

    func stage(turnID: String, store: ChatDraftStore) throws -> OutboxAttachmentStage {
        guard let bytes = store.loadOutboxAttachment(turnID: turnID).value else {
            preconditionFailure("missing protected attachment stage")
        }
        return try JSONDecoder().decode(OutboxAttachmentStage.self, from: bytes)
    }

    func removeRoot() { try? FileManager.default.removeItem(at: root) }
}

@MainActor private struct OutboxAttachmentModel {
    let model: NativeChatModel

    init(sessionID: String, store: ChatDraftStore, service: DeliveryPolicyService) {
        model = NativeChatModel(sessionID: sessionID, api: service, draftStore: store)
        model.readOnly = false
    }
}

@MainActor final class DeliveryPolicyService: NativeChatService {
    struct StartRequest {
        let text: String
        let attachments: [ChatAttachmentPayload]
        let reasoningEffort: String?
        let submissionKey: String?
    }

    var uploaded: [Data] = []
    var posts: [[ChatAttachmentPayload]] = []
    var startRequests: [StartRequest] = []
    var beforeStart: (() -> Void)?
    var holdUpload = false
    var uploadStarted: CheckedContinuation<Void, Never>?
    var heldUpload: CheckedContinuation<Void, Never>?
    var carriesIdentity = false
    var supportsEffort = false
    var carriesRunSubmissionIdentity: Bool { carriesIdentity }
    var supportsReasoningEffort: Bool { supportsEffort }

    func uploadOutboxAttachment(sessionID: String, name: String, mime: String,
                                bytes: Data) async throws -> ChatAttachmentPayload {
        uploaded.append(bytes)
        if holdUpload {
            await withCheckedContinuation { continuation in
                heldUpload = continuation
                uploadStarted?.resume()
                uploadStarted = nil
            }
        }
        return ChatAttachmentPayload(name: name, path: "/files/" + name,
            mime: mime, size: bytes.count, isImage: false)
    }

    func startNativeTurn(sessionID: String, text: String,
                         attachments: [ChatAttachmentPayload]) async throws -> String {
        try await startNativeTurn(
            sessionID: sessionID, text: text, attachments: attachments,
            reasoningEffort: nil, submissionKey: nil)
    }

    func startNativeTurn(sessionID: String, text: String,
                         attachments: [ChatAttachmentPayload],
                         reasoningEffort: String?,
                         submissionKey: String?) async throws -> String {
        beforeStart?()
        startRequests.append(StartRequest(
            text: text, attachments: attachments,
            reasoningEffort: reasoningEffort, submissionKey: submissionKey))
        posts.append(attachments)
        return "outbox-receipt-run"
    }

    func history(sessionID: String, before: Int?) async throws -> ChatSnapshot { throw URLError(.unsupportedURL) }
    func startNativeTurn(sessionID: String, text: String) async throws -> String { throw URLError(.unsupportedURL) }
    func stopNativeTurn(streamID: String) async throws { throw URLError(.unsupportedURL) }
    func streamNativeTurn(streamID: String, lastEventID: String?,
                          onFrame: (SSEFrame) async throws -> Bool) async throws {
        throw URLError(.unsupportedURL)
    }
}
