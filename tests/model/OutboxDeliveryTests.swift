import Foundation

extension ModelTests {
    static func outboxTimelineOverlayTests() throws {
        var outbox = MessageOutbox()
        let accepted = ChatQueuedTurn(text: "Waiting for its turn", attachments: [],
            composerText: "Waiting for its turn", origin: .userInput, automaticAfterStreamID: nil,
            delivery: .accepted, admittedAt: 1, acceptedRunID: "run-next")
        outbox.adopt([accepted])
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
        outbox.adopt([])
        precondition(overlay.rows(outbox: outbox, transcript: transcript).isEmpty,
                     "removing an Outbox entry invalidates its display row")
        print("OUTBOX_TIMELINE_OVERLAY_PASS")
    }

    @MainActor static func outboxDeliveryTests() {
        let model = NativeChatModel(sessionID: "policy", api: DeliveryPolicyService())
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
                expect(!model.canSend && model.canAcceptMessage, "failed receipt persistence does not prevent new local admission")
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
}

@MainActor final class DeliveryPolicyService: NativeChatService {
    var uploaded: [Data] = []
    var posts: [[ChatAttachmentPayload]] = []
    var holdUpload = false
    var uploadStarted: CheckedContinuation<Void, Never>?
    var heldUpload: CheckedContinuation<Void, Never>?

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
