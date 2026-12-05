import Foundation

private struct DispatchEditingLease {
    let editing: Bool
}

extension NativeChatModel {
    @discardableResult
    func acceptMessage(
        attachments: [ChatAttachmentPayload] = [],
        localAttachments: PersistedAttachmentBatch? = nil
    ) async -> Bool {
        admitMessage(attachments: attachments, localAttachments: localAttachments)
    }

    @discardableResult
    func admitMessage(
        attachments: [ChatAttachmentPayload] = [],
        localAttachments: PersistedAttachmentBatch? = nil
    ) -> Bool {
        guard let turn = admitDraft(
            attachments: attachments,
            localAttachments: localAttachments,
            dispatch: true)
        else { return false }
        if turn.steerRunID != nil, let runID = turn.steerRunID {
            Task { [weak self] in
                await self?.dispatchAdmittedSteer(id: turn.id, runID: runID)
            }
        } else {
            requestOutboxDispatch()
        }
        return true
    }

    private func admitDraft(
        attachments: [ChatAttachmentPayload],
        localAttachments: PersistedAttachmentBatch?,
        dispatch: Bool
    ) -> ChatQueuedTurn? {
        guard canAcceptMessage else {
            error = "消息未保存：本地发送记录暂时不可用，请先修复本地数据。"
            return nil
        }
        let original = draft
        let typed = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let localBatch = localAttachments.flatMap { $0.items.isEmpty ? nil : $0 }
        guard !typed.isEmpty || !attachments.isEmpty || localBatch != nil else { return nil }

        let origin: ChatSendOrigin = typed.isEmpty ? .systemPlaceholder : .userInput
        let text = typed.isEmpty ? Self.attachmentOnlyText : typed
        let id = UUID().uuidString
        let currentRun = currentSteerRunID
        let steerRunID = sendMode == .steer && attachments.isEmpty && localBatch == nil ? currentRun : nil
        let interruptRunID = sendMode == .interrupt ? currentRun : nil
        var staged: [OutboxAttachmentReference] = []

        if let localBatch {
            guard attachments.isEmpty,
                  let store = draftStore,
                  queuedTurns.count < ChatQueuedTurn.maximumCount
            else { return nil }
            switch messageOutbox.stageAttachments(
                localBatch,
                turnID: id,
                sessionID: sessionID,
                to: store)
            {
            case .staged(let references):
                staged = references
            case .invalid:
                error = "附件数据无法读取，原草稿已保留。"
                return nil
            case .writeFailed:
                error = "附件未能保存，原草稿已保留。"
                return nil
            }
        }

        guard let admission = messageOutbox.preparingAdmission(
            id: id,
            text: text,
            attachments: attachments,
            composerText: original,
            origin: origin,
            activeRunID: streamID,
            historyEnd: confirmedHistoryEnd,
            knownIDs: Self.recoveryKnownIDs(in: buffer.messages),
            submissionKey: RunSubmissionIdentity.make(),
            reasoningEffort: api.supportsReasoningEffort ? requestedReasoningEffort : nil,
            steerRunID: steerRunID,
            stagedAttachments: staged)
        else {
            error = "队列已满（最多 \(ChatQueuedTurn.maximumCount) 条），本次草稿和附件已保留。"
            return nil
        }
        guard commitQueueMutation(admission.entries) else {
            if localBatch != nil, let store = draftStore {
                let rollback = store.saveOutboxAttachment(turnID: id, value: nil)
                if !rollback.succeeded {
                    _ = messageOutbox.reconcileAttachmentStages(sessionID: sessionID, to: store)
                }
            }
            queueSaveFailed = true
            error = "消息未保存，草稿和附件已保留。"
            return nil
        }

        clearOriginalDraft(original)
        error = nil
        notice = steerRunID == nil ? "消息已保存，等待发送。" : "补充指令已保存，等待发送。"
        if let localBatch, let store = draftStore {
            let consumed = store.consumeOutboxAttachmentDraft(localBatch)
            if consumed.succeeded {
                settledLocalAttachmentIDs = localBatch.items.map(\.id)
            } else {
                error = "消息已保存；本地附件草稿尚未清理，将在上传前重试。"
            }
        }
        if steerRunID == nil {
            noteAdmittedMessage(admission.turn)
            settleAcceptedAttachments(attachments.map(\.path))
        } else {
            settledAttachmentPaths = []
        }
        recordRuntimeLog(
            .info,
            "send",
            "outbox admit count=\(queuedTurns.count) chars=\(text.count) attachments=\(attachments.count)")

        if steerRunID == nil, let interruptRunID {
            Task { [weak self] in
                guard let self, self.streamID == interruptRunID, !self.runtimeRetired, !self.suspended else {
                    return
                }
                await self.stop()
                self.requestOutboxDispatch()
            }
        } else if dispatch, steerRunID == nil {
            requestOutboxDispatch()
        }
        return admission.turn
    }

    private var currentSteerRunID: String? {
        guard canSendWhileRunning, case .active(let run) = observedRun, streamID == run else {
            return nil
        }
        return run
    }

    func canSteerQueuedTurn(id: String) -> Bool {
        currentSteerRunID != nil
            && messageOutbox.indexOfSteerableTurn(id) != nil
            && !queueRecoveryPaused
            && queueEditingTurnID == nil
            && attachmentPreparationID == nil
    }

    @discardableResult
    func steerQueuedTurn(id: String) async -> Bool {
        guard canSteerQueuedTurn(id: id),
              let runID = currentSteerRunID,
              let index = messageOutbox.indexOfSteerableTurn(id)
        else { return false }
        var next = queuedTurns
        let key = next[index].submissionKey ?? RunSubmissionIdentity.make()
        guard next[index].beginSubmission(
            submissionKey: key,
            at: Date().timeIntervalSince1970)
        else { return false }
        next[index].steerRunID = runID
        guard commitQueueMutation(next) else { return false }
        sendingWhileRunning = true
        await dispatchAdmittedSteer(id: id, runID: runID)
        return true
    }

    private func dispatchAdmittedSteer(id: String, runID: String) async {
        defer { sendingWhileRunning = false }
        guard let turn = queuedTurns.first(where: {
            $0.id == id && $0.steerRunID == runID && $0.state == .submitting
        }) else { return }
        do {
            let result: AdmittedSteerResult
            if suspended || streamID != runID || stopping || Task.isCancelled {
                result = .refused
            } else {
                result = try await api.steerAdmittedNativeTurn(
                    sessionID: sessionID,
                    runID: runID,
                    text: turn.text)
            }
            guard let index = queuedTurns.firstIndex(where: {
                $0.id == id && $0.steerRunID == runID && $0.state == .submitting
            }) else { return }
            var next = queuedTurns
            if result == .accepted {
                next.remove(at: index)
                if commitQueueMutation(next) {
                    notice = "补充指令已加入当前回复。"
                }
            } else {
                guard next[index].markRejected(),
                      next[index].retryAfterRejection(
                        submissionKey: RunSubmissionIdentity.make(),
                        at: Date().timeIntervalSince1970)
                else { return }
                next[index].steerRunID = nil
                next[index].historyEnd = nil
                if commitQueueMutation(next) {
                    notice = "本轮未接收补充指令，消息已保存待发送。"
                }
            }
        } catch {
            if let index = queuedTurns.firstIndex(where: {
                $0.id == id && $0.steerRunID == runID
            }) {
                var next = queuedTurns
                _ = next[index].markAmbiguous()
                _ = commitQueueMutation(next)
            }
            notice = "补充指令是否送达尚未确认，已保留原记录，不会重发。"
        }
        requestOutboxDispatch()
    }

    func requestOutboxDispatch() {
        guard !messageOutbox.dispatchInFlight else {
            messageOutbox.dispatchRequestedWhileInFlight = true
            return
        }
        refreshServerFIFOAuthority()
        if messageOutbox.nextQueuedMessage() != nil {
            // The transcript is the user's acknowledgement boundary. A queued
            // row must become a bubble at admission time, before any network,
            // history or execution-authority work. Keeping the bubble out of
            // the transcript until a later probe is what made a tapped message
            // look lost while its durable Outbox row was already safe.
            flush()
        }
        if messageOutbox.nextQueuedMessage() == nil,
           !running,
           activeTurnRecovery == nil,
           queuedTurns.contains(where: { $0.state == .accepted })
        {
            Task { [weak self] in
                _ = self?.adoptServerFIFOHead()
            }
            return
        }
        Task { [weak self] in
            await self?.drainOutbox(manual: false)
        }
    }

    @discardableResult
    private func drainOutbox(manual: Bool) async -> Bool {
        let editingLease = DispatchEditingLease(editing: queueEditingTurnID != nil)
        guard !messageOutbox.dispatchInFlight else { return false }
        messageOutbox.dispatchInFlight = true
        defer {
            messageOutbox.dispatchInFlight = false
            if messageOutbox.dispatchRequestedWhileInFlight {
                messageOutbox.dispatchRequestedWhileInFlight = false
                requestOutboxDispatch()
            }
        }

        var submittedAny = false
        var passes = 0
        while passes <= queuedTurns.count {
            passes += 1
            guard !runtimeRetired,
                  !recoveryOnly,
                  !suspended,
                  !stopping,
                  attachmentPreparationID == nil,
                  !editingLease.editing,
                  let candidate = messageOutbox.nextQueuedMessage()
            else { return submittedAny }

            let freshKeyedCandidate = canSubmitFreshKeyedMessage(candidate)
            if !manual,
               queueUserPaused
                   || localRecordIssues[.queuePause] != nil
                   || (queueRecoveryPaused && !freshKeyedCandidate)
            {
                return submittedAny
            }
            if running {
                if freshKeyedCandidate {
                    // Each keyed admission owns its own request and Run. The
                    // server decides whether it runs now or enters its queue.
                } else if canSendWhileRunning {
                    // Compatibility path for a backend without keyed FIFO.
                } else {
                    return submittedAny
                }
            } else {
                guard canAcceptMessage else { return submittedAny }
                // Keep the current Run and its recovery receipt intact until
                // the server has accepted this independent keyed request.
                // Moving old evidence before the POST would make a refused or
                // ambiguous new request detach a reply that is still running.
                guard freshKeyedCandidate || canSend else { return submittedAny }
            }

            var current = candidate
            if !current.stagedAttachments.isEmpty {
                guard await prepareOutboxAttachments(id: current.id),
                      let refreshed = queuedTurns.first(where: {
                          $0.id == current.id && $0.state == .queued
                      })
                else { return submittedAny }
                current = refreshed
            }

            let accepted = await submitQueuedMessage(current)
            submittedAny = submittedAny || accepted
            if accepted {
                if api.carriesRunSubmissionIdentity && api.separatesRunAndHistory {
                    continue
                }
                if running { return submittedAny }
                continue
            }

            // A failed or unknown row is evidence only. Continue with the next
            // queued message without replaying this one.
            if running && !(api.carriesRunSubmissionIdentity && api.separatesRunAndHistory) {
                return submittedAny
            }
        }
        return submittedAny
    }

    func sendAcceptedMessageImmediately(turnID: String) async -> Bool {
        guard queuedTurns.contains(where: { $0.id == turnID && $0.state == .queued })
        else { return false }
        if let turn = queuedTurns.first(where: { $0.id == turnID }) {
            noteAdmittedMessage(turn)
            flush()
        }
        let admitted = await drainOutbox(manual: true)
        let stillQueued = queuedTurns.contains {
            $0.id == turnID && $0.state == .queued
        }
        guard !stillQueued else { return false }
        return admitted
    }

    private func parkStaleUnknownObservationForNewerMessage() {
        guard activeTurnRecovery == nil,
              pendingSend == nil,
              !observedRun.isActive,
              observedRun.isUnknown
        else { return }
        observedRun = .none
        unavailableRunStatusID = nil
        reapedTransportRunID = nil
        submissionDisposition = .none
        pendingAbsent = false
    }

    @discardableResult
    func flushQueuedIfNeeded(
        completedStreamID: String? = nil,
        expectedTurnID: String? = nil
    ) async -> Bool {
        guard !runtimeRetired, !recoveryOnly else { return false }
        if let expectedTurnID {
            guard let expected = queuedTurns.first(where: { $0.id == expectedTurnID }) else {
                return false
            }
            if expected.state == .accepted || expected.state == .delivered {
                return !running && adoptServerFIFOHead()
            }
            guard expected.state == .queued else { return false }
        } else if messageOutbox.nextQueuedMessage() == nil {
            if !running, queuedTurns.contains(where: { $0.state == .accepted }) {
                return adoptServerFIFOHead()
            }
            return false
        }
        return await drainOutbox(manual: false)
    }

    private func submitQueuedMessage(_ queued: ChatQueuedTurn) async -> Bool {
        guard queued.state == .queued,
              queued.steerRunID == nil,
              let submission = messageOutbox.preparingSubmission(
                  id: queued.id,
                  historyEnd: confirmedHistoryEnd,
                  knownIDs: Self.recoveryKnownIDs(in: buffer.messages),
                  carriesSubmissionKey: api.carriesRunSubmissionIdentity),
              commitQueueMutation(submission.entries)
        else {
            error = "无法安全保存待发送状态，未向服务器提交。请修复本地存储后重试。"
            return false
        }
        let slashCommand = submission.turn.attachments.isEmpty
            ? ChatSlashCommand.parse(submission.turn.text)
            : nil
        noteAdmittedMessage(submission.turn)
        flush()
        return await performQueuedSubmit(submission.turn, slashCommand: slashCommand)
    }

    @discardableResult
    private func migrateQueuedMessages(to targetSessionID: String) async -> Bool {
        guard !targetSessionID.isEmpty,
              targetSessionID != sessionID,
              let sourceStore = draftStore,
              let targetStore = makeDraftStoreForSession?(targetSessionID),
              targetStore.supportsProtectedOutboxAttachments
        else { return false }

        let moving = queuedTurns.filter { $0.state == .queued }
        guard !moving.isEmpty else { return false }
        let targetLoaded = targetStore.loadQueuedResult()
        guard targetLoaded.result.succeeded else { return false }
        let targetExisting: [ChatQueuedTurn]
        if let bytes = targetLoaded.value {
            guard let decoded = ChatSendQueueCodec.decode(bytes) else { return false }
            targetExisting = decoded
        } else {
            targetExisting = []
        }
        let movingIDs = Set(moving.map(\.id))
        let movingKeys = Set(moving.compactMap(\.submissionKey))
        guard targetExisting.allSatisfy({
            !movingIDs.contains($0.id)
                && ($0.submissionKey.map { !movingKeys.contains($0) } ?? true)
        }), targetExisting.count + moving.count <= ChatQueuedTurn.maximumCount else {
            return false
        }

        var writtenStageIDs: [String] = []
        for turn in moving where !turn.stagedAttachments.isEmpty {
            let loaded = sourceStore.loadOutboxAttachment(turnID: turn.id)
            guard loaded.result.succeeded,
                  let bytes = loaded.value,
                  let stage = try? JSONDecoder().decode(OutboxAttachmentStage.self, from: bytes),
                  stage.turnID == turn.id,
                  (try? stage.validated(sessionID: sessionID)) != nil else {
                rollbackMovedAttachments(writtenStageIDs, from: targetStore)
                return false
            }
            var migrated = stage
            migrated.batch = PersistedAttachmentBatch(
                version: stage.batch.version,
                sessionID: targetSessionID,
                items: stage.batch.items.map { item in
                    let data: Data
                    if case .pending = item.state {
                        data = item.data
                    } else {
                        data = Data()
                    }
                    return PersistedAttachmentDraft(
                        id: item.id,
                        name: item.name,
                        mime: item.mime,
                        byteCount: item.byteCount,
                        data: data,
                        state: item.state,
                        reuploading: item.reuploading)
                })
            guard (try? migrated.validated(sessionID: targetSessionID)) != nil,
                  let encoded = try? JSONEncoder().encode(migrated),
                  targetStore.saveOutboxAttachment(turnID: turn.id, value: encoded).succeeded else {
                rollbackMovedAttachments(writtenStageIDs, from: targetStore)
                return false
            }
            writtenStageIDs.append(turn.id)
        }

        guard let mergedBytes = ChatSendQueueCodec.encode(targetExisting + moving),
              targetStore.saveQueued(mergedBytes).succeeded else {
            rollbackMovedAttachments(writtenStageIDs, from: targetStore)
            return false
        }
        let remaining = queuedTurns.filter { $0.state != .queued }
        guard commitQueueMutation(remaining) else {
            _ = targetStore.saveQueued(targetLoaded.value)
            rollbackMovedAttachments(writtenStageIDs, from: targetStore)
            return false
        }
        recordRuntimeLog(
            .info,
            "send",
            "writable-fork moved=\(moving.count) target=\(targetSessionID)")
        return true
    }

    private func rollbackMovedAttachments(_ turnIDs: [String], from store: ChatDraftStore) {
        for turnID in turnIDs {
            _ = store.saveOutboxAttachment(turnID: turnID, value: nil)
        }
    }

    private func performQueuedSubmit(
        _ queued: ChatQueuedTurn,
        slashCommand: ChatSlashCommand.Match?
    ) async -> Bool {
        let submissionKey = queued.submissionKey
        let hasOlderRunOwnership = running || streamTask != nil
            || observedRun.isActive || activeTurnRecovery != nil
        guard !runtimeRetired, !recoveryOnly,
              let pending = PendingSend(queuedTurn: queued)
        else { return false }

        if !hasOlderRunOwnership {
            cancelArchiveBackfill()
            publishTask?.cancel()
            publishTask = nil
            revision &+= 1
        }
        submitting = true
        if !hasOlderRunOwnership {
            if case .settled = observedRun { observedRun = .none }
            lastFinalizedRecord = nil
            if let cleared = draftStore?.saveRunOutcome(nil) {
                if cleared.succeeded {
                    recordSuccessfulLocalWrite(record: .runOutcome)
                } else {
                    recordLocalWrite(cleared, record: .runOutcome)
                }
            }
            error = nil
            notice = slashCommand.flatMap(ChatSlashCommand.submissionNotice(for:))
            pendingSlashCommand = slashCommand
            lastEventID = nil
            pendingAbsent = false
            settledAttachmentPaths = []
        }

        if !hasOlderRunOwnership {
            var turn = ChatTranscript()
            turn.messages = buffer.messages + [
                ChatMessage(
                    id: pending.id,
                    role: "user",
                    content: pending.text,
                    timestamp: pending.createdAt,
                    sourceIndex: nil,
                    attachmentPaths: pending.attachments.map(\.path),
                    delivery: .submitting),
            ]
            turn.tools = buffer.tools
            latestSubmissionFocus = ChatTurnFocusProof(
                localID: pending.id,
                historyEnd: pending.historyEnd,
                knownIDs: pending.knownIDs,
                text: pending.text,
                attachmentPaths: Set(pending.attachments.map(\.path)))
            buffer = turn
            flush()
        }

        if pending.origin == .systemPlaceholder {
            ChatAttachmentPlaceholderStore.shared.rememberLocal(
                scope: displayScope,
                sessionID: sessionID,
                id: pending.id)
            placeholderCandidates.append(PlaceholderCandidate(
                localID: pending.id,
                historyEnd: pending.historyEnd,
                knownIDs: pending.knownIDs,
                text: pending.text,
                attachmentPaths: Set(pending.attachments.map(\.path))))
        }

        let key = api.carriesRunSubmissionIdentity ? pending.submissionKey : nil
        do {
            let received: AdmittedRunReceipt
            let keyedGatewayAdmission = api.carriesRunSubmissionIdentity && api.separatesRunAndHistory
            let isCurrent: @MainActor () -> Bool = { [weak self] in
                guard let self else { return false }
                return !self.runtimeRetired
                    && !self.suspended
                    && self.queuedTurns.contains {
                        $0.id == queued.id
                            && $0.state == .submitting
                            && $0.submissionKey == submissionKey
                    }
            }
            if hasOlderRunOwnership {
                guard api.carriesRunSubmissionIdentity,
                      api.separatesRunAndHistory,
                      let key,
                      RunSubmissionIdentity.valid(key)
                else {
                    throw NativeChatServiceError.submissionIdentityUnsupported
                }
                received = try await api.startAdmittedNativeTurn(
                    sessionID: sessionID,
                    text: pending.text,
                    attachments: pending.attachments,
                    reasoningEffort: pending.reasoningEffort,
                    submissionKey: key,
                    replayingSince: nil,
                    isCurrent: isCurrent)
            } else if key == nil {
                let runID = try await api.startNativeTurn(
                    sessionID: sessionID,
                    text: pending.text,
                    attachments: pending.attachments,
                    reasoningEffort: pending.reasoningEffort)
                guard !runID.isEmpty else {
                    throw ChatCoreError.malformed("queued Run identity missing")
                }
                received = AdmittedRunReceipt(runID: runID, sessionVerified: true)
            } else {
                received = try await api.startAdmittedNativeTurn(
                    sessionID: sessionID,
                    text: pending.text,
                    attachments: pending.attachments,
                    reasoningEffort: pending.reasoningEffort,
                    submissionKey: key,
                    replayingSince: nil,
                    isCurrent: isCurrent)
            }

            capacityRetryAttempt = 0
            capacityRetryTask?.cancel()
            capacityRetryTask = nil
            capacityRetryTicket = nil
            noteRunRecoveryState()
            guard !Task.isCancelled, isCurrent() else {
                markUnknownIfSending(id: queued.id, submissionKey: submissionKey)
                return false
            }

            let previousActiveReceipt = activeTurnRecovery
            if keyedGatewayAdmission {
                // The sent row is now the durable source of truth for this
                // POST. Persist it before any compatibility receipt is moved.
                guard markSentWithoutReceipt(id: queued.id, runID: received.runID) else {
                    submissionDisposition = .acceptedUnretired
                    pauseQueueForRecovery()
                    messageOutbox.failClosedAfterPersistenceFailure(id: queued.id)
                    setDelivery(.outboxUncertain, for: pending.id)
                    submitting = false
                    notice = "服务端已接收消息，但本地发送状态未能保存。原消息已保留，请勿重发。"
                    flush()
                    return true
                }
                if hasOlderRunOwnership {
                    // The older Run keeps the active receipt and SSE cursor.
                    // This keyed row owns only its own admission until the
                    // server FIFO promotes it after the current Run settles.
                    setDelivery(.accepted, for: pending.id)
                    settleAcceptedAttachments(pending.attachments.map(\.path))
                    submitting = false
                    notice = "消息已提交，服务端将按会话顺序处理。"
                    flush()
                    return true
                }
                if let previous = previousActiveReceipt {
                    let archived = messageOutbox.archiveAcceptedReceiptAsMessage(
                        previous,
                        in: draftStore)
                    if archived.succeeded {
                        recordSuccessfulLocalWrite(record: .activeRun)
                    } else {
                        recordLocalWrite(archived, record: .activeRun)
                        submissionDisposition = .acceptedUnretired
                        pauseQueueForRecovery()
                    }
                }
            } else if previousActiveReceipt != nil {
                if !markSentWithoutReceipt(id: queued.id, runID: received.runID) {
                    submissionDisposition = .acceptedUnretired
                    pauseQueueForRecovery()
                }
            } else {
                let recoverySaved = rememberAcceptedTurn(
                    runID: received.runID,
                    text: pending.text,
                    attachments: pending.attachments,
                    knownIDs: pending.knownIDs,
                    pendingSend: pending,
                    command: slashCommand)
                if recoverySaved, let receipt = activeTurnRecovery {
                    _ = settleAcceptedReceipt(receipt)
                } else {
                    markSentWithoutReceipt(id: queued.id, runID: received.runID)
                    submissionDisposition = .acceptedUnretired
                    pauseQueueForRecovery()
                    notice = "服务端已接收消息，但本地恢复记录未能保存。请勿重发，稍后同步。"
                }
            }
            setDelivery(.accepted, for: pending.id)
            settleAcceptedAttachments(pending.attachments.map(\.path))
            submitting = false

            if activeTurnRecovery == nil {
                // A verified receipt can attach directly, while a
                // status-only Gateway response needs the durable FIFO head
                // reconstructed before its Run can be streamed.
                if received.sessionVerified {
                    resumeAcceptedSubmission(received)
                } else if !adoptServerFIFOHead(preferredTurnID: queued.id) {
                    flush()
                }
            } else if activeTurnRecovery?.runID == received.runID {
                resumeAcceptedSubmission(received)
            } else {
                flush()
            }
            return true
        } catch {
            let failure = error
            submitting = false
            if runtimeRetired {
                markUnknownIfSending(id: queued.id, submissionKey: submissionKey)
                return false
            }
            // The model's revision also advances when an unrelated history
            // refresh starts. The exact outbox row and submission key, not
            // that presentation revision, own this POST's result.
            guard queuedTurns.contains(where: {
                $0.id == queued.id
                    && $0.state == .submitting
                    && $0.submissionKey == pending.submissionKey
            }) else {
                return false
            }
            if api.requiresWritableSessionFork(after: failure) {
                await recoverReadOnlySessionAfterRefusal(
                    queued: queued,
                    submissionKey: submissionKey,
                    failure: failure)
                return false
            }
            if api.isSubmissionConflict(failure) {
                markUnknown(id: queued.id)
                submissionDisposition = .none
                pendingAbsent = false
                setDelivery(.outboxUncertain, for: pending.id)
                self.error = nil
                notice = "服务端发现同提交标识的状态冲突，未自动换键重发；请检查原消息结果。"
                recordRuntimeLog(.error, "send", "post conflict category=\(Self.runtimeErrorCategory(failure))")
                _ = handleAuthenticationFailure(failure)
                flush()
                return false
            }
            if api.definitivelyRefusedSubmission(after: failure) {
                markFailed(id: queued.id)
                submissionDisposition = .none
                pendingAbsent = false
                setDelivery(.unconfirmed, for: pending.id)
                self.error = nil
                notice = "服务端未接收这条消息，原文已保留在发送队列，可安全重试。"
                recordRuntimeLog(.error, "send", "post refused category=\(Self.runtimeErrorCategory(failure))")
                _ = handleAuthenticationFailure(failure)
                flush()
                return false
            }

            markUnknown(id: queued.id)
            submissionDisposition = .none
            setDelivery(.unconfirmed, for: pending.id)
            self.error = nil
            notice = "正在确认这条消息的结果，原文已保留；新消息继续使用自己的提交标识。"
            recordRuntimeLog(.error, "send", "post unknown category=\(Self.runtimeErrorCategory(failure))")
            _ = handleAuthenticationFailure(failure)
            flush()
            return false
        }
    }

    private func recoverReadOnlySessionAfterRefusal(
        queued: ChatQueuedTurn,
        submissionKey: String?,
        failure: Error
    ) async {
        guard let index = queuedTurns.firstIndex(where: {
            $0.id == queued.id
                && $0.state == .submitting
                && $0.submissionKey == submissionKey
        }) else { return }
        var prepared = queuedTurns
        let migrationKey = RunSubmissionIdentity.make()
        guard prepared[index].markRejected(),
              prepared[index].retryAfterRejection(
                submissionKey: migrationKey,
                at: Date().timeIntervalSince1970),
              commitQueueMutation(prepared)
        else {
            error = "服务端拒绝直接写入，且本地迁移状态未能保存；原消息不会重发。"
            pauseQueueForRecovery()
            return
        }
        do {
            guard let forkID = try await api.writableSessionFork(for: sessionID),
                  await migrateQueuedMessages(to: forkID)
            else {
                throw NativeChatServiceError.submissionIdentityUnsupported
            }
            notice = "当前会话已创建可写分支，待发送消息已迁移。"
            onWritableSessionFork?(forkID)
        } catch let recoveryFailure {
            if handleAuthenticationFailure(recoveryFailure) { return }
            guard queuedTurns.contains(where: {
                $0.id == queued.id
                    && $0.state == .rejected
                    && $0.submissionKey == migrationKey
            }) else { return }
            setDelivery(.unconfirmed, for: "local-outbox-\(queued.id)")
            error = nil
            notice = "服务端拒绝直接写入，原消息和附件仍保留在本机；可安全重试。"
            recordRuntimeLog(
                .error,
                "send",
                "writable-fork failed category=\(Self.runtimeErrorCategory(failure))/\(Self.runtimeErrorCategory(recoveryFailure))")
        }
    }

    private func markFailed(id: String) {
        guard let index = queuedTurns.firstIndex(where: { $0.id == id }) else { return }
        var next = queuedTurns
        guard next[index].markRejected() else { return }
        _ = commitQueueMutation(next)
    }

    private func markUnknown(id: String) {
        guard let index = queuedTurns.firstIndex(where: { $0.id == id }) else { return }
        var next = queuedTurns
        guard next[index].markAmbiguous() else { return }
        _ = commitQueueMutation(next)
    }

    private func markUnknownIfSending(id: String, submissionKey: String?) {
        guard let index = queuedTurns.firstIndex(where: {
            $0.id == id
                && $0.state == .submitting
                && $0.submissionKey == submissionKey
        }) else { return }
        var next = queuedTurns
        guard next[index].markAmbiguous() else { return }
        _ = commitQueueMutation(next)
    }

    @discardableResult
    private func markSentWithoutReceipt(id: String, runID: String) -> Bool {
        guard let index = queuedTurns.firstIndex(where: { $0.id == id }) else { return false }
        var next = queuedTurns
        guard next[index].accept(runID: runID) else { return false }
        return commitQueueMutation(next)
    }

    private func prepareOutboxAttachments(id: String) async -> Bool {
        guard attachmentPreparationID == nil,
              !runtimeRetired,
              !suspended,
              queueEditingTurnID == nil,
              let store = draftStore,
              let row = queuedTurns.first(where: { $0.id == id && $0.state == .queued }),
              !row.stagedAttachments.isEmpty
        else { return false }
        attachmentPreparationID = id
        defer { attachmentPreparationID = nil }
        let result = await outboxAttachmentDelivery.prepare(
            row,
            in: sessionID,
            store: store,
            service: api,
            isCurrent: { [self] in
                !runtimeRetired
                    && !suspended
                    && attachmentPreparationID == id
                    && queuedTurns.contains(where: {
                        $0.id == id
                            && $0.state == .queued
                            && $0.stagedAttachments == row.stagedAttachments
                    })
            },
            onDraftTransferred: { [self] ids in
                settledLocalAttachmentIDs = ids
            })
        guard !runtimeRetired, !suspended, !Task.isCancelled else { return false }
        switch result {
        case .prepared(let attachments):
            guard let index = queuedTurns.firstIndex(where: {
                $0.id == id
                    && $0.state == .queued
                    && $0.stagedAttachments == row.stagedAttachments
            }) else { return false }
            var next = queuedTurns
            next[index].attachments = attachments
            next[index].stagedAttachments = []
            return commitQueueMutation(next)
        case .unavailable:
            error = "待发附件无法读取，消息已保留，未提交。"
        case .draftTransferFailed:
            error = "附件草稿尚未安全转移，消息已保留，未提交。"
        case .receiptWriteFailed:
            error = "附件上传结果未能保存，原始数据已保留，消息未提交。"
        case .uploadFailed:
            error = "附件暂未上传，消息与原始数据已保留，可稍后重试。"
        case .cancelled:
            break
        }
        return false
    }

    private func adoptServerFIFOHead(preferredTurnID: String? = nil) -> Bool {
        guard !runtimeRetired,
              !suspended,
              !running,
              !readOnly,
              !recoveryRecordsUnreadable,
              !reconciling,
              !observedRun.isActive,
              activeTurnRecovery == nil,
              let head = queuedTurns
                  .filter({ $0.state == .accepted && $0.acceptedRunID != nil })
                  .min(by: {
                      if let preferredTurnID {
                          let leftPreferred = $0.id == preferredTurnID
                          let rightPreferred = $1.id == preferredTurnID
                          if leftPreferred != rightPreferred { return leftPreferred }
                      }
                      return $0.createdAt < $1.createdAt
                  }),
              let run = head.acceptedRunID,
              let key = head.submissionKey,
              RunSubmissionIdentity.valid(key)
        else { return false }
        let command = head.attachments.isEmpty ? ChatSlashCommand.parse(head.text) : nil
        var receipt = ActiveTurnRecovery(
            runID: run,
            historyEnd: head.historyEnd,
            knownIDs: head.knownIDs,
            text: head.text,
            attachmentPaths: Set(head.attachments.map(\.path)),
            pendingSendID: head.localMessageID,
            queuedTurnID: head.id,
            submissionKey: key,
            submittedAt: head.submittedAt)
        if let command {
            switch command.kind {
            case .compress, .reset:
                receipt.commandAllowsEmptyReply = true
            case .other:
                break
            }
        }
        let saved = replaceAcceptedReceipt(receipt)
        guard saved.succeeded else {
            recordLocalWrite(saved, record: .activeRun)
            pauseQueueForRecovery()
            return false
        }
        let runIndexSaved = api.adoptServerQueuedRunIdentity(sessionID: sessionID, runID: run)
        if !runIndexSaved {
            outboxStorageHealth = .degraded(reason: "queued Run index not saved")
            pauseQueueForRecovery()
            scheduleAutomaticReconciliation()
        }
        if !settleAcceptedReceipt(receipt) {
            submissionDisposition = .acceptedUnretired
            pauseQueueForRecovery()
        }
        cancelArchiveBackfill()
        confirmedHistoryEnd = nil
        pendingSlashCommand = command
        lastEventID = nil
        var turn = ChatTranscript()
        turn.messages = buffer.messages
        if !turn.messages.contains(where: { $0.id == head.localMessageID }) {
            turn.messages.append(
                ChatMessage(
                    id: head.localMessageID,
                    role: "user",
                    content: head.text,
                    timestamp: head.admittedAt,
                    attachmentPaths: head.attachments.map(\.path),
                    delivery: .accepted))
        }
        turn.tools = buffer.tools
        buffer = turn
        resumeAcceptedSubmission(AdmittedRunReceipt(
            runID: run,
            sessionVerified: !api.separatesRunAndHistory))
        return runIndexSaved
    }

    private func resumeAcceptedSubmission(_ received: AdmittedRunReceipt) {
        if received.sessionVerified {
            streamID = received.runID
            observedRun.observe(.active(runID: received.runID))
            attach(streamID: received.runID)
        } else if let receipt = activeTurnRecovery, receipt.runID == received.runID {
            probeAcceptedRun(receipt)
        }
        flush()
    }

    func removeQueuedTurn(id: String) {
        guard attachmentPreparationID != id,
              queueEditingTurnID == nil,
              !reconciling
        else { return }
        guard case .replacement(let next) = messageOutbox.removingQueuedTurn(id: id) else {
            return
        }
        if commitQueueMutation(next) {
            retireDiscardedPendingTransactions(ids: [id])
        }
    }

    private func retryQueuedTurn(
        id: String,
        allowSubmitting: Bool = false,
        allowProvenAmbiguous: Bool = false
    ) -> Bool {
        guard let index = queuedTurns.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let originalState = queuedTurns[index].state
        guard allowSubmitting || originalState == .queued || originalState == .rejected
                || (allowProvenAmbiguous && originalState == .ambiguous) else {
            return false
        }
        var next = queuedTurns
        let retryKey = RunSubmissionIdentity.make()
        let retryTime = Date().timeIntervalSince1970
        if originalState == .ambiguous {
            guard allowProvenAmbiguous,
                  next[index].retryAfterProvenAbsence(
                    submissionKey: retryKey,
                    at: retryTime)
            else { return false }
        } else if originalState == .rejected {
            guard next[index].retryAfterRejection(
                submissionKey: retryKey,
                at: retryTime)
            else { return false }
        } else {
            guard next[index].retryAfterRejection(
                submissionKey: retryKey,
                at: retryTime)
            else { return false }
        }
        next[index].submittedAt = nil
        next[index].historyEnd = nil
        next[index].knownIDs = []
        next[index].keyedReplayAttempts = nil
        next[index].acceptedRunID = nil
        next[index].steerRunID = nil
        next[index].terminalStatus = nil
        next[index].terminalAllowsEmptyReply = nil
        next[index].commandAllowsEmptyReply = nil
        next[index].admittedAt = Date().timeIntervalSince1970
        next[index].admittedReasoningEffort = api.supportsReasoningEffort ? requestedReasoningEffort : nil
        next[index].submissionKey = next[index].submissionKey ?? retryKey
        guard commitQueueMutation(next) else { return false }
        clearRecoveryPauseAfterQueueProof()
        return true
    }

    func stableCoveredHistory(
        earliest: Int?,
        isCurrent: @MainActor () -> Bool
    ) async throws -> (head: ChatSnapshot, covered: ChatSnapshot)? {
        let head = try await api.readHistoryPage(sessionID: sessionID, before: nil)
        guard isCurrent(), head.sessionID == sessionID, !head.readOnly else { return nil }
        let covered = try await HistorySyncCoordinator.cover(
            head: head,
            earliest: earliest,
            maxPages: 128) { id, before in
                try await api.readHistoryPage(sessionID: id, before: before)
            }
        guard isCurrent() else { return nil }
        let current = try await api.readHistoryPage(sessionID: sessionID, before: nil)
        guard isCurrent(),
              current.sessionID == sessionID,
              !current.readOnly,
              current.olderOffset == head.olderOffset,
              current.rawMessageEndIndex == head.rawMessageEndIndex,
              current.messages == head.messages,
              current.tools == head.tools
        else { return nil }
        return (head, covered)
    }

    func prepareQueuedTurnForRetry(id: String) async -> Bool {
        guard queueEditingTurnID == nil,
              !running,
              !submitting,
              !loading,
              !syncing,
              !reconciling,
              let index = queuedTurns.firstIndex(where: { $0.id == id })
        else { return false }
        let original = queuedTurns[index]
        if original.state == .rejected {
            return retryQueuedTurn(id: id)
        }
        guard original.state == .ambiguous else { return original.state == .queued }
        guard original.acceptedRunID == nil else {
            error = "这条消息已提交，等待任务状态确认；不会再次发送。"
            return false
        }
        guard original.steerRunID == nil else {
            error = "补充指令结果未确认，不能作为普通消息重发。可保留或移除本地记录。"
            return false
        }
        guard original.hasRecoveryEvidence, let historyEnd = original.historyEnd else {
            error = "这条消息暂时无法确认是否送达，请同步后再决定如何处理。"
            return false
        }

        reconciling = true
        submissionDisposition = .reconciling
        defer {
            reconciling = false
            if submissionDisposition == .reconciling {
                submissionDisposition = .none
            }
        }
        let generation = revision
        func stillOwnsProof() -> Bool {
            generation == revision
                && !runtimeRetired
                && !suspended
                && !Task.isCancelled
                && queuedTurns.first(where: { $0.id == id }) == original
        }
        do {
            let snapshot = try await readDeliveryEvidenceHead()
            guard stillOwnsProof() else { return false }
            guard snapshot.sessionID == sessionID,
                  !snapshot.readOnly,
                  snapshot.activeRunEvidence == .absent
            else {
                error = "暂时无法确认这条消息是否已结束。队列已保留，不会重复发送。"
                return false
            }
            let content = try await HistorySyncCoordinator.cover(
                head: snapshot,
                earliest: historyEnd,
                maxPages: 128) { id, before in
                    try await api.readHistoryPage(sessionID: id, before: before)
                }
            guard stillOwnsProof() else { return false }
            var proof = snapshot
            if content.olderOffset < snapshot.olderOffset {
                proof = try ChatSnapshot(
                    page: content,
                    run: SessionRunEvidence(
                        sessionID: snapshot.sessionID,
                        evidence: .absent,
                        pendingControls: snapshot.gatewayPendingControls))
            }
            let decision = original.resolution(in: [proof])
            guard decision != .failed else {
                error = "尚不能确认消息是否送达，已保留原消息。"
                return false
            }
            switch decision {
            case .delivered:
                var next = queuedTurns
                guard let currentIndex = next.firstIndex(where: { $0.id == id }) else {
                    return false
                }
                next.remove(at: currentIndex)
                guard commitQueueMutation(next) else { return false }
                notice = "已确认这条消息此前送达；队列记录已清除，不会重复发送。"
                return false
            case .absent:
                guard retryQueuedTurn(id: id, allowProvenAmbiguous: true) else { return false }
                error = nil
                notice = "已确认后台没有这条消息，现在可以重试发送。"
                return true
            case .failed:
                error = "上一条待发送消息可能已经送达，暂不重复提交。"
                return false
            }
        } catch {
            guard stillOwnsProof() else { return false }
            if handleAuthenticationFailure(error) { return false }
            historyFresh = false
            self.error = "同步队列消息失败：" + HermesErrorPresentation.userMessage(for: error)
            return false
        }
    }

    @discardableResult
    private func commitQueueMutation(_ next: [ChatQueuedTurn]) -> Bool {
        guard !runtimeRetired, !queueRecoveryUnreadable else { return false }
        let result = messageOutbox.commit(next, to: draftStore)
        if result.succeeded {
            outboxAttachmentDelivery.retainReceipts(for: next)
        }
        guard result.succeeded else {
            recordLocalWrite(result, kind: .queue)
            outboxStorageHealth = .degraded(reason: result.failure?.rawValue ?? "diskWrite")
            pauseQueueForRecovery()
            error = "无法保存队列变更，原记录已保留；请检查本地存储。"
            return false
        }
        recordSuccessfulLocalWrite(record: .queuedTurns)
        if stageCleanupFailed {
            error = "消息已保存；本地附件暂存尚未清理，请重新验证队列写入。"
        }
        queueSaveFailed = false
        return true
    }

    func beginQueuedTurnEdit(id: String) -> ChatQueuedTurn? {
        let editing: Bool = queueEditingTurnID != nil
        guard attachmentPreparationID == nil,
              !editing,
              let turn = queuedTurns.first(where: { $0.id == id && $0.state == .queued })
        else { return nil }
        queueEditingTurnID = id
        return turn
    }

    func cancelQueuedTurnEdit(id: String) {
        guard queueEditingTurnID == id else { return }
        queueEditingTurnID = nil
    }

    func commitQueuedTurnEdit(id: String, composerText: String) -> Bool {
        guard queueEditingTurnID == id,
              case .replacement(let next) = messageOutbox.editingQueuedTurn(
                  id: id,
                  composerText: composerText,
                  attachmentOnlyText: Self.attachmentOnlyText),
              commitQueueMutation(next)
        else { return false }
        queueEditingTurnID = nil
        return true
    }

    func updateQueuedTurn(id: String, text: String) -> Bool {
        guard attachmentPreparationID != id, queueEditingTurnID == nil else {
            return false
        }
        switch messageOutbox.updatingQueuedTurn(id: id, text: text) {
        case .replacement(let next):
            return commitQueueMutation(next)
        case .rejected(.conflicting):
            error = "这条消息尚未确认是否送达，暂不能编辑。"
            return false
        case .rejected:
            return false
        }
    }

    func clearRecoveryPauseAfterQueueProof() {
        guard messageOutbox.recoveryPaused,
              !recoveryOnly,
              !recoveryRecordsUnreadable,
              pendingSend == nil,
              activeTurnRecovery == nil,
              outboxStorageHealth == .ok,
              !messageOutbox.stageCleanupBlocksNetworkMutation,
              !messageOutbox.attachmentOwnershipUnverified,
              localRecordIssues[.pendingSend] == nil,
              localRecordIssues[.activeRun] == nil,
              localRecordIssues[.queuedTurns] == nil,
              localRecordIssues[.queuePause] == nil
        else { return }
        queueRecoveryPaused = false
    }

    private static func recoveryKnownIDs(in messages: [ChatMessage]) -> Set<String> {
        Set(messages.suffix(ChatQueuedTurn.maximumKnownIDs).map(\.id))
    }

    func moveQueuedTurn(id: String, before targetID: String) {
        guard attachmentPreparationID == nil,
              queueEditingTurnID == nil,
              !reconciling,
              case .replacement(let next) = messageOutbox.movingQueuedTurn(id: id, before: targetID)
        else { return }
        _ = commitQueueMutation(next)
    }

    func setQueuedTurns(_ turns: [ChatQueuedTurn]) {
        guard attachmentPreparationID == nil,
              queueEditingTurnID == nil,
              !reconciling
        else { return }
        switch messageOutbox.replacingQueuedTurns(turns) {
        case .replacement(let next):
            let discarded = Set(queuedTurns.map(\.id)).subtracting(next.map(\.id))
            if commitQueueMutation(next) {
                queueClearRefusal = nil
                retireDiscardedPendingTransactions(ids: discarded)
            } else {
                queueClearRefusal = "无法保存队列变更，原记录已保留。"
            }
        case .rejected(.protected):
            let protected = queuedTurns.filter {
                $0.state == .submitting || $0.state == .accepted
                    || $0.state == .delivered || $0.id == activeTurnRecovery?.queuedTurnID
            }.count
            queueClearRefusal = "有 \(protected) 条消息正在发送或等待回复，无法清除；请等结果出来再试。"
        case .rejected:
            return
        }
    }

    private func retireDiscardedPendingTransactions(ids: Set<String>) {
        guard !ids.isEmpty,
              let pending = pendingSend,
              let queuedTurnID = pending.queuedTurnID,
              ids.contains(queuedTurnID),
              activeTurnRecovery?.queuedTurnID.map(ids.contains) != true
        else { return }
        guard clearPendingSend(expectedID: pending.id) else { return }
        ChatAttachmentPlaceholderStore.shared.forgetLocal(
            scope: displayScope,
            sessionID: sessionID,
            id: pending.id)
        buffer.messages.removeAll { $0.id == pending.id }
        submissionDisposition = .none
        pendingHistoryWalk = nil
        pendingAbsent = false
        flush()
    }

    func setQueueAutomaticDispatchPaused(_ paused: Bool) {
        guard paused || !recoveryRecordsUnreadable else { return }
        let saved = draftStore?.saveQueueUserPaused(paused) ?? .ok
        guard saved.succeeded else {
            if paused { queueUserPaused = true }
            recordLocalWrite(saved, record: .queuePause)
            pauseQueueForRecovery()
            notice = "队列暂停设置保存失败，自动发送仍已暂停。"
            return
        }
        queueUserPaused = paused
        recordSuccessfulLocalWrite(record: .queuePause)
        if !paused {
            queueRecoveryPaused = false
            requestOutboxDispatch()
        }
        recordRuntimeLog(.info, "send", paused ? "queue auto-dispatch paused" : "queue auto-dispatch resumed")
    }

    func canDispatchSelectedQueuedTurn(id: String) -> Bool {
        guard attachmentPreparationID == nil,
              !runtimeRetired,
              !reconciling,
              queueEditingTurnID == nil,
              !submitting,
              !loading,
              !syncing,
              !stopping,
              let selected = queuedTurns.first(where: { $0.id == id })
        else { return false }
        return selected.state != .submitting && selected.state != .accepted
            && selected.state != .delivered
    }

    @discardableResult
    func dispatchSelectedQueuedTurn(id: String) async -> Bool {
        guard canDispatchSelectedQueuedTurn(id: id),
              let selected = queuedTurns.first(where: { $0.id == id })
        else { return false }
        if selected.state == .rejected || selected.state == .ambiguous {
            guard await prepareQueuedTurnForRetry(id: id) else { return false }
        }
        guard markQueuedTurnForManualDispatch(id: id) else { return false }
        return await drainOutbox(manual: true)
    }

    @discardableResult
    func markQueuedTurnForManualDispatch(id: String) -> Bool {
        guard queueEditingTurnID == nil,
              let index = queuedTurns.firstIndex(where: { $0.id == id }),
              queuedTurns[index].state == .queued,
              queuedTurns[index].steerRunID == nil
        else { return false }
        var next = queuedTurns
        if index != 0 {
            let selected = next.remove(at: index)
            next.insert(selected, at: 0)
        }
        next[0].automaticAfterStreamID = nil
        guard next != queuedTurns else {
            clearRecoveryPauseAfterQueueProof()
            return true
        }
        guard commitQueueMutation(next) else { return false }
        clearRecoveryPauseAfterQueueProof()
        return true
    }

    @discardableResult
    func retryQueuePersistence() -> LocalStoreWriteResult {
        guard !runtimeRetired, !queueRecoveryUnreadable, !pendingRecoveryUnreadable else {
            return .failed(.corruptFile)
        }
        let repaired = messageOutbox.repairPersistence(in: draftStore)
        guard repaired.pending.succeeded else {
            recordLocalWrite(repaired.pending, record: .pendingSend)
            return repaired.pending
        }
        guard repaired.queue.succeeded else {
            recordLocalWrite(repaired.queue, record: .queuedTurns)
            return repaired.queue
        }
        recordSuccessfulLocalWrite(record: .queuedTurns)
        recordSuccessfulLocalWrite(record: .pendingSend)
        if let failure = repaired.repairedPendingFailure {
            pendingRecoveryUnreadable = true
            recordLocalIssue(.pendingSend, failure: repaired.pendingUnreadableFailure ?? failure)
        }
        if let failure = repaired.repairedAcceptedFailure {
            activeRecoveryUnreadable = true
            recordLocalIssue(.activeRun, failure: repaired.acceptedUnreadableFailure ?? failure)
        }
        guard !repaired.needsAttention else { return .failed(.diskWrite) }
        if localRecordIssues[.queuePause] != nil {
            let saved = draftStore?.saveQueueUserPaused(queueUserPaused) ?? .ok
            guard saved.succeeded else {
                recordLocalWrite(saved, record: .queuePause)
                return saved
            }
            recordSuccessfulLocalWrite(record: .queuePause)
        }
        clearRecoveryPauseAfterQueueProof()
        return .ok
    }

    #if !canImport(SwiftUI)
        @discardableResult
        func send(attachments: [ChatAttachmentPayload] = []) async -> Bool {
            guard let turn = admitDraft(
                attachments: attachments,
                localAttachments: nil,
                dispatch: false)
            else { return false }
            if turn.steerRunID != nil, let runID = turn.steerRunID {
                await dispatchAdmittedSteer(id: turn.id, runID: runID)
                return true
            }
            return await sendAcceptedMessageImmediately(turnID: turn.id)
        }

        func steer(text: String, composerText: String) async -> Bool {
            let generation = revision
            sendingWhileRunning = true
            defer { sendingWhileRunning = false }
            do {
                let fallback = try await api.steerNativeTurn(sessionID: sessionID, text: text)
                guard generation == revision, !suspended, !Task.isCancelled else { return false }
                if let fallback {
                    error = Self.steerFallbackNotice(fallback)
                    return false
                }
                clearOriginalDraft(composerText)
                error = nil
                notice = "已发送引导，本轮回复继续。"
                return true
            } catch {
                guard generation == revision, !suspended, !Task.isCancelled else { return false }
                if handleAuthenticationFailure(error) { return false }
                self.error = HermesErrorPresentation.userMessage(for: error)
                notice = "暂时无法确认补充消息是否送达，已保留草稿。"
                return false
            }
        }
    #endif

    private static func steerFallbackNotice(_ fallback: String) -> String {
        let reason: String
        switch fallback {
        case "not_running": reason = "本轮已经结束"
        case "stream_dead": reason = "回复流已断开"
        case "no_cached_agent": reason = "服务端没有活跃的 agent"
        case "agent_lacks_steer": reason = "服务端版本不支持引导"
        case "gateway_steer_queued": reason = "网关已改为排队处理"
        default: reason = "服务端未接收消息"
        }
        return "\(reason)，已保留原消息。"
    }

    #if !canImport(SwiftUI)
        func submit(
            text: String,
            attachments: [ChatAttachmentPayload],
            composerText: String,
            consumeDraft: Bool,
            origin: ChatSendOrigin,
            slashCommand: ChatSlashCommand.Match? = nil
        ) async -> Bool {
            if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                draft = composerText
            }
            return await send(attachments: attachments)
        }
    #endif

    func pendingUserMessageID() -> String? {
        buffer.messages.last(where: { $0.delivery != .confirmed })?.id
    }

    func reconcilePending() async -> PendingReconcileResult {
        guard let pending = pendingSend,
              !runtimeRetired,
              !stopping,
              !loading,
              !syncing,
              !reconciling,
              !submitting
        else { return .failed }
        guard pending.queuedTurnID != nil,
              await prepareQueuedTurnForRetry(id: pending.queuedTurnID!)
        else { return .failed }
        return .absent
    }

    @discardableResult
    func resendPending() async -> Bool {
        guard let pending = pendingSend,
              let id = pending.queuedTurnID,
              queuedTurns.contains(where: { $0.id == id })
        else { return false }
        return await replayExactPending(pending)
    }

    func resendExactQueuedTurn(id: String) async -> Bool {
        guard let row = queuedTurns.first(where: {
            $0.id == id && $0.state == .ambiguous
        }), let pending = PendingSend(queuedTurn: row) else {
            return false
        }
        return await replayExactPending(pending)
    }

    func attemptAutomaticKeyedPendingReplay() async -> Bool {
        guard let pending = pendingSend else { return false }
        return await replayExactPending(pending)
    }

    private func replayExactPending(_ pending: PendingSend) async -> Bool {
        guard !runtimeRetired,
              !recoveryOnly,
              !suspended,
              !authenticationRequired,
              !loading,
              !syncing,
              !reconciling,
              !submitting,
              !stopping,
              !sendingWhileRunning,
              !readOnly,
              !recoveryRecordsUnreadable,
              outboxStorageHealth == .ok,
              !messageOutbox.attachmentOwnershipUnverified,
              !messageOutbox.stageCleanupBlocksNetworkMutation,
              api.carriesRunSubmissionIdentity,
              api.separatesRunAndHistory,
              let exact = exactKeyedReplayTurn(for: pending)
        else { return false }
        let key = pending.submissionKey
        let generation = revision
        let isCurrent: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.revision == generation
                && !self.runtimeRetired
                && !self.suspended
                && self.queuedTurns.contains {
                    $0.id == exact.id
                        && ($0.state == .ambiguous || $0.state == .submitting)
                        && $0.submissionKey == key
                }
        }
        let submission: MessageOutbox.Submission
        do {
            let capabilities = try await api.runRecoveryCapabilities()
            let age = Date().timeIntervalSince1970 - pending.createdAt
            guard isCurrent(),
                  capabilities?.idempotencySupported == true,
                  let retention = capabilities?.durableStatusRetentionSeconds,
                  age >= 0,
                  age + 300 < Double(retention),
                  let prepared = messageOutbox.preparingExactReplay(
                    id: exact.id,
                    historyEnd: pending.historyEnd,
                    knownIDs: pending.knownIDs),
                  commitQueueMutation(prepared.entries)
            else { return false }
            submission = prepared
        } catch {
            return false
        }

        submitting = true
        defer { submitting = false }
        error = nil
        notice = "正在按原提交标识确认上一条消息，不会生成重复消息。"
        let command = submission.turn.attachments.isEmpty
            ? ChatSlashCommand.parse(submission.turn.text)
            : nil
        do {
            let received = try await api.startAdmittedNativeTurn(
                sessionID: sessionID,
                text: submission.turn.text,
                attachments: submission.turn.attachments,
                reasoningEffort: submission.turn.admittedReasoningEffort,
                submissionKey: key,
                replayingSince: pending.createdAt,
                isCurrent: isCurrent)
            guard isCurrent() else {
                markUnknownIfSending(id: exact.id, submissionKey: key)
                return false
            }
            guard markSentWithoutReceipt(id: exact.id, runID: received.runID) else {
                messageOutbox.failClosedAfterPersistenceFailure(id: exact.id)
                pauseQueueForRecovery()
                notice = "服务端已确认原消息，但本地发送状态未能保存；不会换键重发。"
                return true
            }
            let recoverySaved = rememberAcceptedTurn(
                runID: received.runID,
                text: submission.turn.text,
                attachments: submission.turn.attachments,
                knownIDs: submission.turn.knownIDs,
                pendingSend: pending,
                command: command)
            if recoverySaved, let receipt = activeTurnRecovery {
                _ = settleAcceptedReceipt(receipt)
            } else {
                submissionDisposition = .acceptedUnretired
                pauseQueueForRecovery()
            }
            setDelivery(.accepted, for: pending.id)
            settleAcceptedAttachments(submission.turn.attachments.map(\.path))
            notice = "已按原提交标识确认上一条消息，没有重复发送。"
            resumeAcceptedSubmission(received)
            return true
        } catch {
            if isCurrent() {
                markUnknownIfSending(id: exact.id, submissionKey: key)
            }
            notice = "暂时无法确认上一条消息，已保留原提交标识，稍后继续确认。"
            return false
        }
    }

    func discardPending(restoreDraft: Bool = true) {
        guard !submitting, !loading, !syncing, !reconciling, let pending = pendingSend else {
            return
        }
        _ = clearPendingSend(expectedID: pending.id)
        ChatAttachmentPlaceholderStore.shared.forgetLocal(
            scope: displayScope,
            sessionID: sessionID,
            id: pending.id)
        buffer.messages.removeAll { $0.id == pending.id }
        pendingAbsent = false
        submissionDisposition = .none
        if restoreDraft,
           pending.queuedTurnID == nil,
           draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !pending.composerText.isEmpty
        {
            draft = pending.composerText
        }
        flush()
    }

    private func setDelivery(_ delivery: ChatDeliveryState, for id: String) {
        guard let index = buffer.messages.firstIndex(where: { $0.id == id }) else { return }
        buffer.messages[index].delivery = delivery
    }
}
