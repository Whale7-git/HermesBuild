import Foundation

extension NativeChatModel {
    /// Production message admission. Return after the local transaction,
    /// not after a network receipt. The dispatcher alone owns ordinary POST.
    @discardableResult
    func acceptMessage(attachments: [ChatAttachmentPayload] = [],
                       localAttachments: PersistedAttachmentBatch? = nil) async -> Bool {
        return admitMessage(attachments: attachments, localAttachments: localAttachments)
    }

    /// Local admission has no suspension point. A send tap must either commit
    /// its Outbox row now or report a local failure now; it must not be lost
    /// when a presentation task is cancelled before its first execution.
    @discardableResult
    func admitMessage(attachments: [ChatAttachmentPayload] = [],
                      localAttachments: PersistedAttachmentBatch? = nil) -> Bool {
        guard canAcceptMessage else { return false }
        let original = draft
        let typed = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let localBatch = localAttachments.flatMap { $0.items.isEmpty ? nil : $0 }
        guard !typed.isEmpty || !attachments.isEmpty || localBatch != nil else { return false }
        let origin: ChatSendOrigin = typed.isEmpty ? .systemPlaceholder : .userInput
        let text = typed.isEmpty ? Self.attachmentOnlyText : typed
        let active = currentSteerRunID
        let id = "queued-" + UUID().uuidString
        let steer = sendMode == .steer && attachments.isEmpty && localBatch == nil ? active : nil
        let interrupt = sendMode == .interrupt ? active : nil
        var staged: [OutboxAttachmentReference] = []
        if let localBatch {
            guard attachments.isEmpty, let store = draftStore,
                  queuedTurns.count < ChatQueuedTurn.maximumCount else { return false }
            switch messageOutbox.stageAttachments(localBatch, turnID: id, sessionID: sessionID, to: store) {
            case .staged(let references): staged = references
            case .invalid:
                self.error = "附件数据无法读取，原草稿已保留。"
                return false
            case .writeFailed:
                self.error = "附件未能保存，原草稿已保留。"
                return false
            }
        }
        let accepted = enqueue(text: text, attachments: attachments,
            composerText: original, origin: origin,
            notice: "消息已保存，等待发送。",
            admissionID: id, steerRunID: steer, stagedAttachments: staged)
        guard accepted else {
            if localBatch != nil, let store = draftStore {
                let rollback = store.saveOutboxAttachment(turnID: id, value: nil)
                if !rollback.succeeded {
                    _ = reconcileOutboxAttachmentStages(sessionID: sessionID, to: store)
                    self.error = "消息未保存；本地附件暂存也未能清理，请检查本地存储。"
                }
            }
            return false
        }
        if let localBatch, let store = draftStore {
            let consumed = store.consumeOutboxAttachmentDraft(localBatch)
            if consumed.succeeded { settledLocalAttachmentIDs = localBatch.items.map(\.id) }
            else { self.error = "消息已保存；本地附件草稿尚未清理，将在上传前重试。" }
        }
        if let steer {
            sendingWhileRunning = true
            Task { [weak self] in await self?.dispatchAdmittedSteer(id: id, runID: steer) }
        } else if let interrupt {
            Task { [weak self] in
                guard let self, self.streamID == interrupt, !self.runtimeRetired,
                      !self.suspended, !Task.isCancelled else { return }
                await self.stop()
                guard self.canSend, !self.queueUserPaused,
                      self.queuedTurns.first?.id == id,
                      case .settled(let run, _) = self.observedRun, run == interrupt else { return }
                await self.flushQueuedIfNeeded(expectedTurnID: id)
            }
        } else { requestOutboxDispatch() }
        return true
    }

    private var currentSteerRunID: String? {
        guard canSendWhileRunning, case .active(let run) = observedRun, streamID == run else {
            return nil
        }
        return run
    }

    func canSteerQueuedTurn(id: String) -> Bool {
        currentSteerRunID != nil && messageOutbox.indexOfSteerableTurn(id) != nil &&
            !queueRecoveryPaused && queueEditingTurnID == nil &&
            attachmentPreparationID == nil && serverQueueDeliveryID == nil
    }

    @discardableResult
    func steerQueuedTurn(id: String) async -> Bool {
        guard canSteerQueuedTurn(id: id), let runID = currentSteerRunID,
              let index = messageOutbox.indexOfSteerableTurn(id) else { return false }
        var next = queuedTurns
        next[index].delivery = .submitting
        next[index].steerRunID = runID
        next[index].submissionKey = nil
        guard commitQueueMutation(next) else { return false }
        sendingWhileRunning = true
        await dispatchAdmittedSteer(id: id, runID: runID)
        return true
    }

    private func dispatchAdmittedSteer(id: String, runID: String) async {
        defer { sendingWhileRunning = false }
        guard !runtimeRetired,
              let turn = queuedTurns.first(where: { $0.id == id && $0.steerRunID == runID }),
              turn.delivery == .submitting else { return }
        do {
            let result: AdmittedSteerResult
            if suspended || streamID != runID || stopping || Task.isCancelled {
                result = .refused // no network write attempted
            } else {
                result = try await api.steerAdmittedNativeTurn(
                    sessionID: sessionID, runID: runID, text: turn.text)
            }
            guard !runtimeRetired, let index = queuedTurns.firstIndex(where: {
                $0.id == id && $0.steerRunID == runID && $0.delivery == .submitting
            }) else { return }
            var next = queuedTurns
            if result == .accepted {
                next.remove(at: index)
                if commitQueueMutation(next) { notice = "补充指令已加入当前回复。" }
            } else {
                next[index].steerRunID = nil
                next[index].delivery = .waiting
                next[index].submissionKey = api.carriesRunSubmissionIdentity ? RunSubmissionIdentity.make() : nil
                next[index].automaticAfterStreamID = streamID
                if commitQueueMutation(next) { notice = "本轮未接收补充指令，消息已保存待发送。" }
            }
            if queuedTurns.contains(where: { $0.id == id && $0.steerRunID == runID }) {
                retainUnconfirmedSteer(id: id, runID: runID)
            }
        } catch {
            guard !runtimeRetired else { return }
            retainUnconfirmedSteer(id: id, runID: runID)
            notice = "补充指令是否送达尚未确认，已保留原记录，不会重发。"
        }
        sendingWhileRunning = false
        requestOutboxDispatch()
    }

    private func retainUnconfirmedSteer(id: String, runID: String) {
        guard let index = queuedTurns.firstIndex(where: {
            $0.id == id && $0.steerRunID == runID
        }) else { return }
        var next = queuedTurns
        next[index].delivery = .uncertain
        next[index].automaticAfterStreamID = nil
        if !commitQueueMutation(next) {
            // Disk still records submitting: restore maps it to uncertain.
            failClosedOutboxEntryAfterPersistenceFailure(id: id)
        }
        pauseQueueForRecovery()
    }

    /// Resume the oldest durable, never-submitted message. Accepted or
    /// unresolved predecessors remain exact evidence in the Outbox, but a
    /// verified canonical FIFO can accept the later message under a different
    /// idempotency key.
    func requestOutboxDispatch() {
        guard attachmentPreparationID == nil else { return }
        guard let candidate = queuedTurns.first(where: { $0.isUnsubmittedAdmission }) else {
            if let head = queuedTurns.first, head.delivery == .accepted {
                let id = head.id
                Task { [weak self] in
                    guard let self, self.queuedTurns.first?.id == id,
                          !Task.isCancelled else { return }
                    _ = self.adoptServerFIFOHead()
                }
            }
            return
        }
        let needsFIFO = queuedDispatchRequiresServerFIFO(candidate)
        if needsFIFO && !serverFIFOAdmissionVerified {
            refreshServerFIFOAuthority()
            return
        }
        if needsFIFO && !parkQueuedPendingForServerFIFO() { return }
        if running {
            requestServerFIFOAdmission()
            return
        }
        guard serverQueueDeliveryID == nil, canSend, !queueUserPaused, !runtimeRetired, !queueSaveFailed,
              queueEditingTurnID == nil else { return }
        let completedRun: String?
        if case .settled(let id, .completed) = observedRun { completedRun = id }
        else { completedRun = nil }
        if let dependency = candidate.automaticAfterStreamID {
            let verified = completedRun == dependency ||
                api.verifiedTerminalOutcome(sessionID: sessionID, runID: dependency) == .completed ||
                api.wasHistorySettled(sessionID: sessionID, runID: dependency) ||
                archivedRunReplies.contains {
                    $0.runID == dependency && $0.outcome == .completed
                }
            guard verified else { return }
            var next = queuedTurns
            guard let index = next.firstIndex(where: { $0.id == candidate.id }) else { return }
            next[index].automaticAfterStreamID = nil
            guard commitQueueMutation(next) else { return }
        }
        if queueRecoveryPaused && !canDeferOlderRunToServerFIFO {
            guard completedRun != nil, pendingSend == nil,
                  activeTurnRecovery == nil || needsFIFO,
                  localRecordIssues[.queuedTurns] == nil,
                  localRecordIssues[.pendingSend] == nil,
                  localRecordIssues[.activeRun] == nil,
                  localRecordIssues[.queuePause] == nil else { return }
            resumeQueueAfterRecovery()
        }
        guard !queueAutomaticDispatchPaused else { return }
        let id = candidate.id
        Task { [weak self] in
            guard let self, !Task.isCancelled, !self.queueAutomaticDispatchPaused,
                  self.canSend,
                  self.queuedTurns.first(where: { $0.id == id })?.isUnsubmittedAdmission == true,
                  self.queuedTurns.first(where: { $0.id == id })?.automaticAfterStreamID == nil else { return }
            await self.flushQueuedIfNeeded(expectedTurnID: id)
        }
    }

    private func queuedDispatchRequiresServerFIFO(_ candidate: ChatQueuedTurn) -> Bool {
        if pendingSend != nil || messageOutbox.hasUnresolvedDelivery ||
            observedRun.isUnknown ||
            (activeTurnRecovery != nil && !running) {
            return true
        }
        guard let index = queuedTurns.firstIndex(where: { $0.id == candidate.id }) else {
            return true
        }
        return queuedTurns[..<index].contains {
            $0.delivery == .accepted || $0.delivery == .uncertain
        }
    }

    /// Move a queued ambiguous POST back under its existing queue row before a
    /// different message is admitted. Both records keep the original key and
    /// request; only the single global PendingSend slot is released.
    private func parkQueuedPendingForServerFIFO() -> Bool {
        guard let pending = pendingSend else { return true }
        guard let id = pending.queuedTurnID,
              let index = queuedTurns.firstIndex(where: { $0.id == id }),
              queuedTurns[index].needsReconcile,
              queuedTurns[index].submissionKey == pending.submissionKey,
              queuedTurns[index].text == pending.text,
              queuedTurns[index].attachments == pending.attachments else { return false }
        if queuedTurns[index].delivery != .uncertain {
            var next = queuedTurns
            next[index].delivery = .uncertain
            next[index].automaticAfterStreamID = nil
            guard commitQueueMutation(next) else { return false }
        }
        guard clearPendingSend(expectedID: pending.id) else { return false }
        submissionDisposition = .awaitingDecision
        return true
    }

    /// In canonical mode, deliver subsequent messages to the service FIFO.
    /// Keep accepted IDs on their own Outbox rows until the corresponding
    /// Run becomes the local stream owner. No current Run index is replaced.
    private func requestServerFIFOAdmission() {
        guard serverFIFOAdmissionVerified else {
            refreshServerFIFOAuthority()
            return
        }
        if pendingSend != nil && !parkQueuedPendingForServerFIFO() { return }
        guard serverQueueDeliveryID == nil, attachmentPreparationID == nil, draftStore != nil, canSendWhileRunning,
              !queueAutomaticDispatchPaused, queueEditingTurnID == nil,
              let current = streamID,
              let candidate = queuedTurns.first(where: { $0.isUnsubmittedAdmission }),
              candidate.isUnsubmittedAdmission else { return }
        let id = candidate.id
        let generation = revision
        serverQueueDeliveryID = id
        Task { [weak self] in
            guard let self else { return }
            var accepted = false
            defer {
                if self.serverQueueDeliveryID == id {
                    self.serverQueueDeliveryID = nil
                    if accepted || !self.running { self.requestOutboxDispatch() }
                }
            }
            // Discovery is read-only. A deployment lacking canonical authority
            // remains on the same local FIFO without any extra POST.
            guard self.revision == generation, !Task.isCancelled,
                  !self.runtimeRetired, !self.suspended, !self.queueAutomaticDispatchPaused,
                  self.queueEditingTurnID == nil,
                  self.canSendWhileRunning, self.streamID == current,
                  let initialIndex = self.queuedTurns.firstIndex(where: { $0.id == id && $0.isUnsubmittedAdmission }),
                  self.queuedTurns[..<initialIndex].allSatisfy({
                      $0.delivery == .accepted || $0.delivery == .uncertain
                  }) else { return }
            if !self.queuedTurns[initialIndex].stagedAttachments.isEmpty {
                guard await self.prepareOutboxAttachments(id: id) else { return }
            }
            guard await self.api.verifiesServerFIFOAdmission(),
                  self.revision == generation, !Task.isCancelled,
                  self.serverQueueDeliveryID == id,
                  !self.stopping, !self.queueAutomaticDispatchPaused, self.queueEditingTurnID == nil,
                  self.canSendWhileRunning, self.streamID == current,
                  let index = self.queuedTurns.firstIndex(where: { $0.id == id && $0.isUnsubmittedAdmission }),
                  self.queuedTurns[..<index].allSatisfy({
                      $0.delivery == .accepted || $0.delivery == .uncertain
                  }),
                  self.queuedTurns[index].stagedAttachments.isEmpty else { return }
            // The earlier Run can still be writing history, so a FIFO
            // admission records exact identity but no history boundary.
            guard let submission = self.messageOutbox.preparingSubmission(id: id, historyEnd: nil,
                      knownIDs: Self.recoveryKnownIDs(in: self.buffer.messages), carriesSubmissionKey: true),
                  let key = submission.turn.submissionKey,
                  self.commitQueueMutation(submission.entries) else { return }
            let exact = submission.turn
            do {
                let received = try await self.api.enqueueAdmittedNativeTurn(
                    sessionID: self.sessionID, text: exact.text, attachments: exact.attachments,
                    reasoningEffort: exact.admittedReasoningEffort, submissionKey: key,
                    isCurrent: { [weak self] in
                        guard let self else { return false }
                        return !self.runtimeRetired && !self.suspended && !self.stopping &&
                            self.revision == generation && self.streamID == current &&
                            !self.queueAutomaticDispatchPaused && self.queueEditingTurnID == nil &&
                            self.serverQueueDeliveryID == id &&
                            self.queuedTurns.contains(where: { $0.id == id &&
                                $0.delivery == .submitting && $0.submissionKey == key })
                    })
                guard !self.runtimeRetired,
                      let i = self.queuedTurns.firstIndex(where: { $0.id == id &&
                          $0.submissionKey == key && $0.delivery == .submitting }) else { return }
                var updated = self.queuedTurns
                if let run = received {
                    guard !run.isEmpty, run != current,
                          !updated.contains(where: { $0.acceptedRunID == run }) else {
                        throw ChatCoreError.malformed("duplicate queued Run identity")
                    }
                    updated[i].acceptedRunID = run
                    updated[i].delivery = .accepted
                    accepted = self.commitQueueMutation(updated)
                } else {
                    // nil means no request left the device.
                    updated[i].delivery = .waiting
                    updated[i].submittedAt = nil
                    _ = self.commitQueueMutation(updated)
                }
            } catch {
                guard !self.runtimeRetired,
                      let i = self.queuedTurns.firstIndex(where: { $0.id == id &&
                          $0.submissionKey == key && $0.delivery == .submitting }) else { return }
                var updated = self.queuedTurns
                updated[i].delivery = .uncertain
                updated[i].automaticAfterStreamID = nil
                _ = self.commitQueueMutation(updated)
                self.pauseQueueForRunRecovery()
                self.notice = "排队消息是否送达尚未确认，原消息已保留。"
            }
        }
    }

    /// The remote task is already accepted, so adoption is observation,
    /// not another POST. It is independent of local queue pause.
    private func adoptServerFIFOHead() -> Bool {
        guard !runtimeRetired, !suspended, !running, !readOnly,
              !recoveryRecordsUnreadable, !reconciling,
              !observedRun.isActive, !unresolvedExecutionOrDelivery, pendingSend == nil,
              activeTurnRecovery == nil, serverQueueDeliveryID == nil,
              let head = queuedTurns.first,
              head.delivery == .accepted, let run = head.acceptedRunID,
              let key = head.submissionKey, RunSubmissionIdentity.valid(key) else { return false }
        let command = head.attachments.isEmpty ? ChatSlashCommand.parse(head.text) : nil
        var receipt = ActiveTurnRecovery(runID: run, historyEnd: nil,
            knownIDs: head.knownIDs, text: head.text,
            attachmentPaths: Set(head.attachments.map(\.path)),
            pendingSendID: head.localMessageID, queuedTurnID: head.id,
            submissionKey: key, submittedAt: head.submittedAt)
        if let command {
            switch command.kind {
            case .compress, .reset: receipt.commandAllowsEmptyReply = true
            case .other: break
            }
        }
        let saved = replaceAcceptedReceipt(receipt)
        guard saved.succeeded else {
            recordLocalWrite(saved, record: .activeRun)
            pauseQueueForRecovery()
            return false
        }
        guard api.adoptServerQueuedRunIdentity(sessionID: sessionID, runID: run) else {
            outboxStorageHealth = .degraded(reason: "queued Run index not saved")
            pauseQueueForRecovery()
            scheduleAutomaticReconciliation()
            return false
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
            turn.messages.append(ChatMessage(id: head.localMessageID, role: "user",
                content: head.text, timestamp: head.admittedAt,
                attachmentPaths: head.attachments.map(\.path), delivery: .accepted))
        }
        turn.tools = buffer.tools
        buffer = turn
        resumeAcceptedSubmission(AdmittedRunReceipt(runID: run,
            sessionVerified: !api.separatesRunAndHistory))
        return true
    }

    /// Both ordinary and server-queued acknowledgements enter here after
    /// receipt persistence. A Session-verified receipt can subscribe directly.
    /// A canonical Gateway may omit `session_id` from the 202 envelope; that
    /// receipt must first prove the exact Run against the authenticated status
    /// endpoint. Attaching optimistically hid the accepted Run from recovery
    /// and left a queued follower waiting for a terminal that never arrived.
    private func resumeAcceptedSubmission(_ received: AdmittedRunReceipt) {
        streamID = received.runID
        observedRun.observe(.active(runID: received.runID))
        if received.sessionVerified {
            attach(streamID: received.runID)
        } else if let receipt = activeTurnRecovery, receipt.runID == received.runID {
            probeAcceptedRun(receipt)
        }
        flush()
    }

    #if !canImport(SwiftUI)
    // Offline migration fixtures exercise pre-build247 direct receipts.
    // This historical entry point is not compiled into the iOS product.
    @discardableResult
    func send(attachments: [ChatAttachmentPayload] = []) async -> Bool {
        guard canAcceptMessage else { return false }
        let originalDraft = draft
        // Transitional direct-submit/steer paths still own their composer
        // draft until a receipt. Do not treat a second tap on that same
        // in-flight draft as a different message.
        guard !sendingWhileRunning,
              !submitting || pendingSend?.composerText != originalDraft else { return false }
        let typed = originalDraft.trimmingCharacters(in:.whitespacesAndNewlines)
        // 服务端要求 message 非空；只有附件时用明确占位，并在用户气泡里显示真实内容。
        // 来源在这里判定一次：用户真的输入了这几个字，就不能算系统占位。
        let origin: ChatSendOrigin = typed.isEmpty && !attachments.isEmpty ? .systemPlaceholder : .userInput
        let text = typed.isEmpty ? (attachments.isEmpty ? "" : Self.attachmentOnlyText) : typed
        guard !text.isEmpty else { return false }
        // 斜杠命令（`/compress` 等）由服务端 agent 解释，客户端只负责原样转发。
        // 这里识别它，是为了在"发出去了但服务端没反应"时给出可读说明，
        // 而不是让用户以为命令静默失败了。识别失败（普通文本）返回 nil，行为不变。
        let slashCommand = attachments.isEmpty ? ChatSlashCommand.parse(text) : nil
        // 运行中按用户选的语义分流；其余情况走原来的整轮发送。
        if running, canSendWhileRunning {
            return await sendWhileRunning(text: text, attachments: attachments,
                                          composerText: originalDraft, origin: origin,
                                          slashCommand: slashCommand)
        }
        // Local acceptance is not execution permission. While the existing
        // dispatcher is being migrated, preserve a new message even if an
        // older Run or delivery receipt prevents another network POST.
        if !canSend || !queuedTurns.isEmpty || queueUserPaused {
            let accepted = enqueue(text: text, attachments: attachments,
                                   composerText: originalDraft, origin: origin,
                                   notice: "消息已保存，等待发送。")
            if accepted && canSend && !queueAutomaticDispatchPaused && queuedTurns.first?.automaticAfterStreamID == nil {
                // Respect FIFO: a new tap cannot bypass older local messages.
                // No suspension until the durable acceptance above has completed.
                Task { [weak self] in
                    guard let self, !Task.isCancelled, !self.queueAutomaticDispatchPaused,
                          self.queuedTurns.first?.automaticAfterStreamID == nil else { return }
                    await self.flushQueuedIfNeeded()
                }
            }
            return accepted
        }
        return await submit(text: text, attachments: attachments, composerText: originalDraft,
                            consumeDraft: true, origin: origin, slashCommand: slashCommand)
    }

    /// 运行中发送：steer 注入 / queue 挂起 / interrupt 先停再发。
    /// 任何一条路径失败都必须把草稿还给用户，不能静默吞掉。
    private func sendWhileRunning(text: String, attachments: [ChatAttachmentPayload],
                                 composerText: String, origin: ChatSendOrigin,
                                 slashCommand: ChatSlashCommand.Match? = nil) async -> Bool {
        switch sendMode {
        case .steer:
            // Neither backend has an attachment-bearing steer contract. Keep
            // the uploaded refs in a complete queued turn instead of claiming
            // success after submitting only its text.
            if !attachments.isEmpty {
                return enqueue(text: text, attachments: attachments, composerText: composerText,
                               origin: origin, notice: "带附件的消息已排队，本轮结束后完整发送。")
            }
            return await steer(text: text, composerText: composerText)
        case .queue:
            return enqueue(text: text, attachments: attachments, composerText: composerText,
                           origin: origin, notice: "已排队，这轮回复结束后自动发出。")
        case .interrupt:
            return await interruptThenSend(text: text, attachments: attachments,
                                           composerText: composerText, origin: origin,
                                           slashCommand: slashCommand)
        }
    }

    #endif

    private func enqueue(text: String, attachments: [ChatAttachmentPayload], composerText: String,
                         origin: ChatSendOrigin, notice: String,
                         admissionID: String = "queued-" + UUID().uuidString,
                         steerRunID: String? = nil,
                         stagedAttachments: [OutboxAttachmentReference] = []) -> Bool {
        guard let admission = messageOutbox.preparingAdmission(
            id: admissionID, text: text, attachments: attachments,
            composerText: composerText, origin: origin, activeRunID: streamID,
            historyEnd: confirmedHistoryEnd,
            knownIDs: Self.recoveryKnownIDs(in: buffer.messages),
            submissionKey: api.carriesRunSubmissionIdentity ? RunSubmissionIdentity.make() : nil,
            reasoningEffort: api.supportsReasoningEffort ? requestedReasoningEffort : nil,
            steerRunID: steerRunID, stagedAttachments: stagedAttachments) else {
            error = "队列已满（最多 \(ChatQueuedTurn.maximumCount) 条），本次草稿和附件已保留。"
            return false
        }
        // Publish and consume the draft only after the complete queue write
        // succeeds. Failed persistence is a rejected local acceptance, not
        // an accepted message that might disappear on restart.
        guard commitQueueMutation(admission.entries) else {
            queueSaveFailed = true
            error = "消息未保存，草稿和附件已保留。"
            return false
        }
        clearOriginalDraft(composerText)
        self.notice = notice
        error = nil
        if steerRunID == nil {
            noteAdmittedMessage(admission.turn)
            settleAcceptedAttachments(attachments.map(\.path))
        }
        else { settledAttachmentPaths = attachments.map(\.path) }
        recordRuntimeLog(.info, "send",
            "queued count=\(queuedTurns.count) chars=\(text.count) attachments=\(attachments.count)")
        // A local admission is a completed user-visible transaction. Publish
        // the Outbox row now; waiting for an unrelated history/network callback
        // made a successful tap look as if the message had disappeared.
        flush()
        return true
    }

    static func queuedSummary(text: String, attachments: [ChatAttachmentPayload]) -> String {
        ChatQueuedTurn(text: text, attachments: attachments, composerText: text,
                       origin: .userInput, automaticAfterStreamID: nil).summary
    }

    /// steer：不打断当前轮，交给服务端在工具边界注入。
    /// 服务端可能拒收（没有活跃 agent、流已结束等），此时降级成排队并明确告知，
    /// 不能假装已经送达。
    #if !canImport(SwiftUI)
    func steer(text: String, composerText: String) async -> Bool {
        let generation = revision
        sendingWhileRunning = true
        defer { sendingWhileRunning = false }
        recordRuntimeLog(.info, "send", "steer start chars=\(text.count)")
        do {
            let fallback = try await api.steerNativeTurn(sessionID: sessionID, text: text)
            guard generation == revision, !suspended, !Task.isCancelled else { return false }
            if let fallback {
                recordRuntimeLog(.warning, "send",
                    "steer refused -> queued")
                return enqueue(text: text, attachments: [], composerText: composerText,
                               origin: .userInput, notice: Self.steerFallbackNotice(fallback))
            }
            error = nil
            clearOriginalDraft(composerText)
            // 引导内容不进本地消息列表：它不是一轮独立发言，服务端会把它并进工具结果。
            notice = "已发送引导，本轮回复继续。"
            recordRuntimeLog(.info, "send", "steer ok")
            return true
        } catch {
            guard generation == revision, !suspended, !Task.isCancelled else { return false }
            if handleAuthenticationFailure(error) { return false }
            // 网络失败：草稿留着，提示重试；不回退成排队（否则用户以为已送达）。
            let failure = HermesErrorPresentation.userMessage(for: error)
            self.error = failure
            notice = "暂时无法确认补充消息是否送达，已保留草稿。"
            recordRuntimeLog(.error, "send", "steer fail category=\(Self.runtimeErrorCategory(error))")
            return false
        }
    }

    /// interrupt：先确认本轮停下，再把这条作为新消息发出。
    /// 停止失败就不发 —— 否则两条回复会同时在跑。
    private func interruptThenSend(text: String, attachments: [ChatAttachmentPayload],
                                   composerText: String, origin: ChatSendOrigin,
                                   slashCommand: ChatSlashCommand.Match? = nil) async -> Bool {
        recordRuntimeLog(.info, "send", "interrupt start")
        if streamID != nil { await stop() }
        guard canSend else {
            notice = "上一条回复尚未确认结束，这条消息未发送，请同步状态。"
            return false
        }
        return await submit(text: text, attachments: attachments, composerText: composerText,
                            consumeDraft: true, origin: origin, slashCommand: slashCommand)
    }

    /// steer 被拒时把服务端原因翻译成用户能懂的一句话。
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
        return "\(reason)，已改为排队，本轮结束后自动发出。"
    }

    #endif

    /// Publish preparation state in the model; the Outbox owns ordering,
    /// validation, upload cancellation and the durable file receipts.
    private func prepareOutboxAttachments(id: String) async -> Bool {
        guard attachmentPreparationID == nil, !runtimeRetired, !suspended,
              queueEditingTurnID == nil, let store = draftStore,
              let row = queuedTurns.first(where: { $0.id == id && $0.isUnsubmittedAdmission }),
              !row.stagedAttachments.isEmpty else { return false }
        attachmentPreparationID = id
        defer { attachmentPreparationID = nil }

        let result = await outboxAttachmentDelivery.prepare(row, in: sessionID, store: store, service: api,
            isCurrent: { [self] in
                !runtimeRetired && !suspended && attachmentPreparationID == id &&
                    queuedTurns.contains(where: { $0.id == id && $0.isUnsubmittedAdmission &&
                        $0.stagedAttachments == row.stagedAttachments })
            }, onDraftTransferred: { [self] ids in
                settledLocalAttachmentIDs = ids
            })
        guard !runtimeRetired, !suspended, !Task.isCancelled else { return false }
        switch result {
        case .prepared(let attachments):
            guard let index = queuedTurns.firstIndex(where: { $0.id == id && $0.isUnsubmittedAdmission }),
                  queuedTurns[index].stagedAttachments == row.stagedAttachments else { return false }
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

    /// Dispatch the oldest eligible turn. The rest remain queued; each later
    /// completion can dispatch the next turn in order.
    @discardableResult
    func flushQueuedIfNeeded(completedStreamID: String? = nil, expectedTurnID: String? = nil) async -> Bool {
        guard !runtimeRetired, !recoveryOnly, !running, !stopping, !suspended, !stopAcknowledged else {
            return false
        }
        if queuedTurns.first?.delivery == .accepted,
           !queuedTurns.contains(where: { $0.isUnsubmittedAdmission }) {
            return adoptServerFIFOHead()
        }
        guard serverQueueDeliveryID == nil, attachmentPreparationID == nil else { return false }
        let candidate: ChatQueuedTurn
        if let expectedTurnID {
            guard let expected = queuedTurns.first(where: { $0.id == expectedTurnID }) else { return false }
            candidate = expected
        } else {
            guard let first = queuedTurns.first(where: { $0.isUnsubmittedAdmission }) else { return false }
            candidate = first
        }
        let needsFIFO = queuedDispatchRequiresServerFIFO(candidate)
        if needsFIFO && !serverFIFOAdmissionVerified {
            refreshServerFIFOAuthority()
            return false
        }
        if needsFIFO && !parkQueuedPendingForServerFIFO() { return false }
        // Removing a submitting entry is owned by the completion path. It
        // must never be dispatched again from a foreground/load callback.
        switch ChatQueueDispatchPlan.make(
            turns: queuedTurns, completedStreamID: completedStreamID,
            paused: queueAutomaticDispatchPaused, editing: queueEditingTurnID != nil,
            deferKeyedPredecessors: needsFIFO) {
        case .blocked:
            return false
        case .admissionRequired(let index):
            pauseQueueForRecovery()
            error = "第 \(index + 1) 条旧版队列消息需要先确认发送设置；尚未向服务器提交。"
            return false
        case .reconcile(let index):
            error = "第 \(index + 1) 条消息的发送结果尚未确认；它仍保留原提交身份，不会被重发。"
            return false
        case .dispatch(let index):
            guard queuedTurns.indices.contains(index), queuedTurns[index].id == candidate.id,
                  queuedTurns[index].steerRunID == nil else { return false }
            guard canSend else { return false }
        }
        guard let queued = queuedTurns.first(where: { $0.id == candidate.id }),
              queued.steerRunID == nil else { return false }
        if !queued.stagedAttachments.isEmpty {
            let wasPaused = queueAutomaticDispatchPaused
            guard await prepareOutboxAttachments(id: queued.id),
                  wasPaused || !queueAutomaticDispatchPaused else { return false }
            return await flushQueuedIfNeeded(completedStreamID: completedStreamID, expectedTurnID: queued.id)
        }
        // Persist the exact pre-POST boundary before dispatch. A crash
        // after this point restores an uncertain turn instead of resending it.
        guard let submission = messageOutbox.preparingSubmission(id: queued.id,
                  historyEnd: confirmedHistoryEnd, knownIDs: Self.recoveryKnownIDs(in: buffer.messages),
                  carriesSubmissionKey: api.carriesRunSubmissionIdentity),
              commitQueueMutation(submission.entries) else {
            error = "无法安全保存待发送状态，未向服务器提交。请修复本地存储后重试。"
            return false
        }
        // 排队的那条本身可能就是命令：重新解析一次，让它在真正发出时
        // 也能拿到「已提交」提示与收尾兜底。不给 `QueuedSend` 加字段是为了
        // 不改变它的持久化编码（`record` 的键集合是既有契约）。
        let slashCommand = queued.attachments.isEmpty ? ChatSlashCommand.parse(queued.text) : nil
        let result = await submitQueued(text: queued.text, attachments: queued.attachments,
                                        composerText: queued.composerText, origin: queued.origin,
                                        slashCommand: slashCommand, queuedTurnID: queued.id)
        guard !runtimeRetired else { return false }
        if result.accepted {
            // performSubmit owns accepted-receipt settlement. A surviving row
            // therefore means that settlement failed and already paused the
            // Outbox. Retrying it here would create a second settlement owner
            // and a second queue write for the same receipt.
        } else if queuedTurns.contains(where: { $0.id == queued.id }) {
            _ = messageOutbox.markingUncertain(id: queued.id).map(commitQueueMutation)
        }
        return result.accepted
    }

    func removeQueuedTurn(id: String) {
        guard attachmentPreparationID != id, queueEditingTurnID == nil, !reconciling else { return }
        guard case .replacement(let next) = messageOutbox.removingQueuedTurn(id: id) else { return }
        if commitQueueMutation(next) {
            retireDiscardedPendingTransactions(ids: [id])
        }
    }

    /// Explicit recovery for a queue turn whose POST result was lost. The
    /// caller has confirmed that the server has no accepted copy.
    private func retryQueuedTurn(id: String) -> Bool {
        guard queuedTurns.first?.id == id,
              queuedTurns.first?.delivery != .submitting,
              let index = queuedTurns.firstIndex(where: { $0.id == id }) else { return false }
        var next = queuedTurns
        next[index].delivery = .waiting
        next[index].automaticAfterStreamID = nil
        next[index].historyEnd = nil
        next[index].knownIDs = []
        next[index].submittedAt = nil
        next[index].admittedAt = Date().timeIntervalSince1970
        next[index].admittedReasoningEffort = api.supportsReasoningEffort
            ? requestedReasoningEffort : nil
        next[index].submissionKey = api.carriesRunSubmissionIdentity
            ? RunSubmissionIdentity.make() : nil
        guard commitQueueMutation(next) else { return false }
        clearRecoveryPauseAfterQueueProof()
        return true
    }

    /// Recover an uncertain queued turn without guessing whether its failed
    /// POST reached the server. In-process failures retain a pending snapshot.
    /// Restored turns use the pre-POST boundary persisted by version 4. Legacy
    /// queue records without evidence stay locked.
    func prepareQueuedTurnForRetry(id: String) async -> Bool {
        guard queueEditingTurnID == nil,
              !running, !submitting, !loading, !syncing, !reconciling,
              queuedTurns.first?.id == id,
              queuedTurns.first?.delivery == .uncertain else { return false }
        guard queuedTurns.first?.steerRunID == nil else {
            error = "补充指令结果未确认，不能作为普通消息重发。可保留或移除本地记录。"
            return false
        }

        restoreKeyedQueuedPendingIfNeeded()
        if let pending = pendingSend, pending.queuedTurnID == id {
            switch await reconcilePending() {
            case .delivered:
                // The common history settlement owns durable removal.
                clearRecoveryPauseAfterQueueProof()
                requestOutboxDispatch()
                return false
            case .absent:
                discardPending(restoreDraft: false)
                guard pendingSend == nil else { return false }
                clearRecoveryPauseAfterQueueProof()
                requestOutboxDispatch()
            case .failed:
                error = pendingDeliveryIsVerified ? "消息已送达，仍需确认任务是否结束。请在恢复中心处理。"
                    : "上一条待发送消息可能已经送达，暂不重复提交。新消息可继续保存。"
                return false
            }
        } else if pendingSend != nil {
            // The failed bubble belongs to an earlier explicit turn. It cannot
            // prove whether this queued POST reached the server, so keep both
            // records locked until the user resolves the visible pending send.
            error = "还有一条消息尚未确认送达，请先处理那条消息。"
            return false
        } else {
            let original = queuedTurns[0]
            guard original.hasRecoveryEvidence, let historyEnd = original.historyEnd else {
                error = "这条消息来自旧版本，暂时无法确认是否送达，请同步后再决定如何处理。"
                return false
            }
            reconciling = true
            // 核对窗口内必须继续挡发送：这是 GET 在途（可能是多次 await、数秒），
            // 放行会让用户或自动 flush 把同一条 uncertain 队列消息再 POST 一次。
            submissionDisposition = .reconciling
            // 但窗口一关就必须结清：`applySnapshot` 刻意绕过 `.reconciling`
            // 不动它（那是并发发送的闸），所以任何提前 return 都得在这里收尾，
            // 否则它会永久挡住发送。
            defer {
                reconciling = false
                if submissionDisposition == .reconciling {
                    // 窗口关闭时账要结清，但落点取决于这笔 POST 有没有结算：
                    // 还留着 pendingSend 说明它可能已经到达服务端，只能落回
                    // 「结果未知」；写成 `.none` 就是放行重发。
                    submissionDisposition = pendingSend == nil ? .none : .awaitingDecision
                }
            }
            let generation = revision
            func stillOwnsProof() -> Bool {
                generation == revision && !runtimeRetired && !suspended && !Task.isCancelled
                    && queuedTurns.first == original && pendingSend == nil
            }
            do {
                let snapshot = try await readDeliveryEvidenceHead()
                guard stillOwnsProof() else { return false }
                guard snapshot.sessionID == sessionID,
                      !snapshot.readOnly, snapshot.activeRunEvidence == .absent else {
                    error = "暂时无法确认上一条消息是否已结束。队列已保留，不会重复发送。"
                    return false
                }
                var pages = [snapshot]
                for _ in 0..<63 where (pages.last?.olderOffset ?? 0) > historyEnd {
                    guard stillOwnsProof(), let cursor = pages.last?.olderOffset else { return false }
                    let older = try await api.readHistoryPage(sessionID: sessionID, before: cursor)
                    guard stillOwnsProof() else { return false }
                    guard older.sessionID == sessionID, !older.readOnly,
                          (api.separatesRunAndHistory || older.activeRunEvidence == .absent),
                          older.rawMessageEndIndex == cursor, older.olderOffset < cursor else {
                        error = "较早的消息暂时无法完整读取，原消息仍保留，请稍后重试。"
                        return false
                    }
                    pages.append(older)
                }
                var verifiedHead = snapshot
                var proof = snapshot
                if pages.count > 1 {
                    // Only the head has execution evidence. Recheck both
                    // content and execution before resolving the receipt.
                    let head = try await readDeliveryEvidenceHead()
                    guard stillOwnsProof() else { return false }
                    guard head.sessionID == sessionID, !head.readOnly,
                          head.activeRunEvidence == .absent,
                          head.olderOffset == snapshot.olderOffset,
                          head.rawMessageEndIndex == snapshot.rawMessageEndIndex,
                          head.messages == snapshot.messages, head.tools == snapshot.tools else {
                        error = "同步期间消息发生变化，请稍后重试。"
                        return false
                    }
                    verifiedHead = head
                    let content = try ChatSnapshot(contentPagesNewestFirst: pages)
                    proof = try ChatSnapshot(page: content, run: SessionRunEvidence(
                        sessionID: head.sessionID, evidence: head.activeRunEvidence,
                        pendingControls: head.gatewayPendingControls))
                }
                let decision = original.resolution(in: [proof])
                guard decision != .failed else {
                    error = "尚不能确认消息是否送达，已保留原消息。"
                    return false
                }
                guard stillOwnsProof() else { return false }
                try applySnapshot(verifiedHead, preserveLoadedOlder: true)
                guard stillOwnsProof(), activeTurnRecovery == nil else {
                    // 证明权已丢，或还有一份已受理未确认结束的 Run：这个 Run 的死活
                    // 现在确认不了，只能记 `.unknown`（无 id 也要锁）。
                    observedRun.observe(.unknown(runID: activeTurnRecovery?.runID))
                    return false
                }
                switch decision {
                case .delivered:
                    guard queuedTurns.first?.id == id else { return false }
                    var next = queuedTurns
                    next.removeFirst()
                    guard commitQueueMutation(next) else {
                        // 送达已被历史证实，锁的是「这条队列记录删不掉」；它不是
                        // 「没送到」，所以只能是 acceptedUnretired。
                        submissionDisposition = .acceptedUnretired
                        return false
                    }
                    submissionDisposition = .none
                    error = nil
                    notice = "已确认这条消息此前送达；队列记录已清除，不会重复发送。"
                    return false
                case .absent:
                    // 完整分页 + 稳定 head 证明服务端没有这条：这一笔待核对事务就此
                    // 结清（随后 `retryQueuedTurn` 会把它排成一条**全新的** POST，
                    // 不是重放旧请求）。不结清的话，`.reconciling` 会一直留在这里。
                    submissionDisposition = .none
                case .failed:
                    // 证据不足（分页不连续 / 窗口没覆盖 boundary / keyed 记录），
                    // 投递结果仍未确定：保持锁，绝不当成 proven absent。
                    submissionDisposition = .awaitingDecision
                    error = "上一条待发送消息可能已经送达，暂不重复提交。新消息可继续保存。"
                    return false
                }
            } catch {
                guard stillOwnsProof() else { return false }
                if handleAuthenticationFailure(error) { return false }
                // 触发源是历史读取失败（D），但这处断言的是「这笔 POST 仍未结算」；
                // 按保守口径留在 pending，历史新鲜度只做记录。
                historyFresh = false
                submissionDisposition = .awaitingDecision
                self.error = "同步队列消息失败：" +
                    HermesErrorPresentation.userMessage(for: error)
                return false
            }
        }

        guard retryQueuedTurn(id: id) else { return false }
        error = nil
        notice = "已确认后台没有这条消息，现在可以重试发送。"
        return true
    }

    /// Publish a queue mutation only after the new complete snapshot is durable.
    /// All local acceptance and edits use the same verified snapshot write.
    @discardableResult
    private func commitQueueMutation(_ next: [ChatQueuedTurn]) -> Bool {
        guard !runtimeRetired, !queueRecoveryUnreadable else { return false }
        let result = commitOutboxSnapshot(next)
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
        clearRecoveryPauseAfterQueueProof()
        return true
    }

    func beginQueuedTurnEdit(id: String) -> ChatQueuedTurn? {
        guard attachmentPreparationID == nil, queueEditingTurnID == nil,
              let turn = queuedTurns.first(where: { $0.id == id && $0.isWaiting })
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
                  id: id, composerText: composerText,
                  attachmentOnlyText: Self.attachmentOnlyText) else { return false }
        // Edit and enqueue share the same durable snapshot transaction.
        guard commitQueueMutation(next) else { return false }
        queueEditingTurnID = nil
        return true
    }

    func updateQueuedTurn(id: String, text: String) -> Bool {
        guard attachmentPreparationID != id, queueEditingTurnID == nil else { return false }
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

    /// Restored legacy and uncertain rows can create a recovery pause even
    /// when every other recovery record is healthy. Explicit removal of the
    /// matching queue and PendingSend evidence retires that cause without
    /// requiring a fresh remote history read. Unknown Run evidence, storage
    /// faults and user pause remain independent and continue to fail closed.
    func clearRecoveryPauseAfterQueueProof() {
        guard messageOutbox.recoveryPaused,
              !recoveryOnly,
              !recoveryRecordsUnreadable,
              !uncertain,
              pendingSend == nil,
              activeTurnRecovery == nil,
              outboxStorageHealth == .ok,
              !messageOutbox.stageCleanupBlocksNetworkMutation,
              !messageOutbox.attachmentOwnershipUnverified,
              localRecordIssues[.pendingSend] == nil,
              localRecordIssues[.activeRun] == nil,
              localRecordIssues[.queuedTurns] == nil,
              localRecordIssues[.queuePause] == nil,
              !queuedTurns.contains(where: {
                  $0.delivery == .submitting || $0.delivery == .uncertain ||
                      ($0.delivery == .waiting && !$0.isUnsubmittedAdmission)
              }) else { return }
        queueRecoveryPaused = false
    }

    /// Recovery only inspects user rows newer than the saved boundary, so IDs
    /// already at or below that boundary are redundant. Keep a bounded recent
    /// suffix so one durable queue record never grows with the whole transcript.
    private static func recoveryKnownIDs(in messages: [ChatMessage]) -> Set<String> {
        let recent = messages.suffix(ChatQueuedTurn.maximumKnownIDs)
        return Set(recent.map(\.id))
    }

    func moveQueuedTurn(id: String, before targetID: String) {
        guard attachmentPreparationID == nil, queueEditingTurnID == nil, !reconciling,
              case .replacement(let next) = messageOutbox.movingQueuedTurn(
                  id: id, before: targetID) else { return }
        commitQueueMutation(next)
    }

    func setQueuedTurns(_ turns: [ChatQueuedTurn]) {
        guard attachmentPreparationID == nil, queueEditingTurnID == nil, !reconciling else { return }
        switch messageOutbox.replacingQueuedTurns(turns) {
        case .replacement(let next):
            let discardedIDs = Set(queuedTurns.map(\.id))
                .subtracting(next.map(\.id))
            if commitQueueMutation(next) {
                queueClearRefusal = nil
                retireDiscardedPendingTransactions(ids: discardedIDs)
            } else {
                queueClearRefusal = "无法保存队列变更，原记录已保留。"
            }
        case .rejected(.protected):
            let protected = queuedTurns.filter {
                $0.delivery == .submitting || $0.delivery == .accepted ||
                    $0.id == activeTurnRecovery?.queuedTurnID
            }.count
            queueClearRefusal = "有 \(protected) 条消息正在发送或等待确认，无法清除；请等结果出来再试。"
        case .rejected:
            return
        }
    }

    /// An explicitly deleted uncertain row owns the last local trace of its
    /// potentially sent POST. Retire only the matching pre-POST evidence.
    /// An accepted Run receipt remains the independent execution owner and
    /// keeps network mutation closed until its existing terminal path settles.
    private func retireDiscardedPendingTransactions(ids: Set<String>) {
        guard !ids.isEmpty, activeTurnRecovery?.queuedTurnID.map(ids.contains) != true,
              let pending = pendingSend,
              let queuedTurnID = pending.queuedTurnID,
              ids.contains(queuedTurnID) else { return }
        guard clearPendingSend(expectedID: pending.id) else { return }
        ChatAttachmentPlaceholderStore.shared.forgetLocal(
            scope: displayScope, sessionID: sessionID, id: pending.id)
        buffer.messages.removeAll { $0.id == pending.id }
        submissionDisposition = queuedTurns.contains {
            $0.delivery == .submitting || $0.delivery == .uncertain
        } ? .awaitingDecision : .none
        pendingHistoryWalk = nil
        pendingAbsent = false
        flush()
        clearRecoveryPauseAfterQueueProof()
    }

    func setQueueAutomaticDispatchPaused(_ paused: Bool) {
        guard paused || !recoveryRecordsUnreadable else { return }
        // Persist intent before enabling automatic POST dispatch. A failed
        // write must fail closed, not forget the user's pause on restart.
        let saved = draftStore?.saveQueueUserPaused(paused) ?? .ok
        guard saved.succeeded else {
            // A failed pause write must not let a later network recovery
            // override the user's explicit wish to stop automatic dispatch.
            if paused { queueUserPaused = true }
            recordLocalWrite(saved, record: .queuePause)
            pauseQueueForRecovery()
            notice = "队列暂停设置保存失败，自动发送仍已暂停。"
            return
        }
        queueUserPaused = paused
        recordSuccessfulLocalWrite(record: .queuePause)
        if !paused && !uncertain && activeTurnRecovery == nil {
            queueRecoveryPaused = false
        }
        if !queueAutomaticDispatchPaused {
            if running, let active = streamID, !queuedTurns.isEmpty {
                // A restored queue has no stream gate. Once the user enables
                // automatic dispatch during the active reply, bind the next
                // turn to that exact stream so it runs only after completion.
                if queuedTurns[0].automaticAfterStreamID == nil {
                    var next = queuedTurns
                    next[0].automaticAfterStreamID = active
                    _ = commitQueueMutation(next)
                }
            } else if !running, !queuedTurns.isEmpty {
                // Enabling the switch is explicit user intent. Dispatch the
                // first ready turn now; later turns remain stream-gated.
                Task { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    await self.flushQueuedIfNeeded()
                }
            }
        }
        recordRuntimeLog(.info, "send",
            paused ? "queue auto-dispatch paused" : "queue auto-dispatch resumed")
    }

    /// Both composer and queue manager must dispatch the exact selected ID.
    /// Stale taps, refused reorder and asynchronous reconciliation never
    /// fall back to a different first item.
    func canDispatchSelectedQueuedTurn(id: String) -> Bool {
        guard attachmentPreparationID == nil, !runtimeRetired, !reconciling, queueEditingTurnID == nil,
              !running, !submitting, !loading, !syncing, !stopping,
              let selected = queuedTurns.first(where: { $0.id == id }) else { return false }
        return selected.delivery != .submitting && selected.delivery != .accepted
    }

    @discardableResult
    func dispatchSelectedQueuedTurn(id: String) async -> Bool {
        guard canDispatchSelectedQueuedTurn(id: id),
              let selected = queuedTurns.first(where: { $0.id == id }) else { return false }
        if selected.delivery == .uncertain {
            guard await prepareQueuedTurnForRetry(id: id) else { return false }
        }
        guard markQueuedTurnForManualDispatch(id: id) else { return false }
        return await flushQueuedIfNeeded(expectedTurnID: id)
    }

    /// An explicit send action is the only migration boundary for a row saved
    /// before request admission existed. The new admission, selected order and
    /// dependency release become durable in one verified queue write.
    @discardableResult
    func markQueuedTurnForManualDispatch(id: String) -> Bool {
        guard queueEditingTurnID == nil,
              let index = queuedTurns.firstIndex(where: { $0.id == id }) else { return false }
        guard queuedTurns[index].delivery == .waiting,
              queuedTurns[index].steerRunID == nil else { return false }
        var next = queuedTurns
        if index != 0 {
            let selected = next.remove(at: index)
            next.insert(selected, at: 0)
        }
        // An unresolved or accepted row keeps ownership of the head.
        next = ChatQueueOrdering.prioritize(next)
        guard next.first?.id == id else {
            error = "前面还有一条发送状态未确认的消息，当前消息不能越过它提交。"
            return false
        }
        if !next[0].admission.isAdmitted {
            guard next[0].submittedAt == nil else {
                error = "这条旧版排队消息还不能确认是否已发送。请先在恢复中心同步状态。"
                return false
            }
            next[0].admittedAt = Date().timeIntervalSince1970
            next[0].admittedReasoningEffort = api.supportsReasoningEffort
                ? requestedReasoningEffort : nil
        }
        if api.carriesRunSubmissionIdentity, next[0].submissionKey == nil {
            next[0].submissionKey = RunSubmissionIdentity.make()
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

    /// Re-run the same verified persistence path without changing queue order,
    /// text, attachment references or delivery state.
    @discardableResult
    func retryQueuePersistence() -> LocalStoreWriteResult {
        guard !runtimeRetired, !queueRecoveryUnreadable, !pendingRecoveryUnreadable else {
            return .failed(.corruptFile)
        }
        let pendingResult = persistPendingSend()
        guard pendingResult.succeeded else { return pendingResult }
        let result = commitOutboxSnapshot(queuedTurns)
        guard result.succeeded else {
            recordLocalWrite(result, record: .queuedTurns)
            outboxStorageHealth = .degraded(reason: result.failure?.rawValue ?? "diskWrite")
            return result
        }
        recordSuccessfulLocalWrite(record: .queuedTurns)
        if localRecordIssues[.activeRun] == nil && localRecordIssues[.pendingSend] == nil &&
            localRecordIssues[.queuedTurns] == nil && !recoveryRecordsUnreadable &&
            !messageOutbox.stageCleanupBlocksNetworkMutation &&
            !messageOutbox.attachmentOwnershipUnverified {
            outboxStorageHealth = .ok
        }
        guard !outboxStorageNeedsAttention else { return .failed(.diskWrite) }
        // Retry the actual current pause intent, never enable dispatch as a
        // side effect of fixing persistence. A failed unpause stays paused.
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

    private struct SubmitResult {
        let accepted: Bool
        let completed: Bool
    }

    #if !canImport(SwiftUI)
    func submit(text: String, attachments: [ChatAttachmentPayload],
                composerText: String, consumeDraft: Bool,
                origin: ChatSendOrigin,
                slashCommand: ChatSlashCommand.Match? = nil) async -> Bool {
        await performSubmit(text: text, attachments: attachments, composerText: composerText,
                            consumeDraft: consumeDraft, origin: origin,
                            slashCommand: slashCommand).completed
    }

    #endif

    /// A queued dispatch removes its durable record only after this method
    /// reports an accepted POST. Keeping acceptance separate from the legacy
    /// Boolean result avoids turning an ambiguous transport error into success.
    private func submitQueued(text: String, attachments: [ChatAttachmentPayload],
                              composerText: String, origin: ChatSendOrigin,
                              slashCommand: ChatSlashCommand.Match?, queuedTurnID: String,
                              replayingSince: Double? = nil) async -> SubmitResult {
        await performSubmit(text: text, attachments: attachments, composerText: composerText,
                            consumeDraft: false, origin: origin,
                            slashCommand: slashCommand, queuedTurnID: queuedTurnID,
                            replayingSince: replayingSince)
    }

    private func performSubmit(text: String, attachments: [ChatAttachmentPayload],
                               composerText: String, consumeDraft: Bool,
                               origin: ChatSendOrigin,
                               slashCommand: ChatSlashCommand.Match?, queuedTurnID: String? = nil,
                               replayingSince: Double? = nil) async -> SubmitResult {
        guard !runtimeRetired, !recoveryOnly else { return SubmitResult(accepted: false, completed: false) }
        let originalDraft: String? = consumeDraft ? draft : nil
        let queuedRequest = queuedTurnID.flatMap { id in
            queuedTurns.first(where: { $0.id == id })
        }
        let startedAt: Double
        let pendingID: String
        if queuedTurnID != nil {
            guard let queuedRequest,
                  case .admitted = queuedRequest.admission,
                  queuedRequest.submittedAt != nil else {
                outboxStorageHealth = .degraded(reason: "queue-admission-missing")
                pauseQueueForRecovery()
                error = "旧版队列记录尚未完成发送设置迁移，本次未发送。"
                return SubmitResult(accepted: false, completed: false)
            }
            startedAt = queuedRequest.submittedAt!
            pendingID = queuedRequest.localMessageID
        } else {
            startedAt = Date().timeIntervalSince1970
            pendingID = "local-" + UUID().uuidString
        }
        cancelArchiveBackfill()
        publishTask?.cancel()
        publishTask = nil
        revision &+= 1
        let generation = revision
        // A queued dispatch already persisted its exact reservation boundary
        // in MessageOutbox. Reuse that timestamp instead of creating a second
        // transaction identity at the PendingSend write.
        // POST 在途 + 本轮已开始：`.submitting` 同时表达这两件事，
        // 这正是「18 个布尔能组合出非法状态」的典型例子。
        submitting = true
        if case .settled = observedRun { observedRun = .none }
        lastFinalizedRecord = nil
        if let cleared = draftStore?.saveRunOutcome(nil) {
            if cleared.succeeded { recordSuccessfulLocalWrite(record: .runOutcome) }
            else { recordLocalWrite(cleared, record: .runOutcome) }
        }
        error = nil
        // 斜杠命令：立刻给出「已提交，等待服务端处理」的可见反馈。
        //
        // 之前命令被当成普通消息静默发出去，用户看到气泡却没有任何状态说明，
        // 无法区分「服务端正在处理」与「服务端根本不认这条命令」。
        // 这里只声明「已提交」——压缩是否真的发生只有服务端知道，
        // 写成「正在压缩」会在服务端不支持时骗人。
        notice = slashCommand.flatMap(ChatSlashCommand.submissionNotice(for:))
        // 记下本轮是命令：收尾时若无可见回应，用它补一句说明。
        pendingSlashCommand = slashCommand
        lastEventID = nil
        // 先挂本地气泡再发 POST：网络往返期间用户就能看到自己发出的内容，
        // 并在失败时凭同一行切换成「结果待核对」。
        // 新建 ChatTranscript 保持原有「新回合从干净累加器开始」的语义
        // （terminal/seenEventIDs 必须归零，否则新流的帧会被 terminal 吞掉）。
        let submissionKey: String?
        if api.carriesRunSubmissionIdentity {
            if queuedTurnID != nil {
                guard let key = queuedRequest?.submissionKey,
                      RunSubmissionIdentity.valid(key) else {
                    submitting = false
                    // 什么都没发出去：POST 根本没离开设备。锁必须落在「本地记录
                    // 不完整」上，不能写成「投递未知」（那会诱使按结果未知处理）。
                    outboxStorageHealth = .degraded(reason: "queue-record-incomplete")
                    pauseQueueForRecovery()
                    error = "发送记录不完整，本次未发送。"
                    return SubmitResult(accepted: false, completed: false)
                }
                submissionKey = key
            } else { submissionKey = RunSubmissionIdentity.make() }
        } else { submissionKey = nil }
        let effort = api.supportsReasoningEffort
            ? (queuedTurnID == nil ? requestedReasoningEffort : queuedRequest?.admittedReasoningEffort)
            : nil
        // 记下这次 POST 的完整快照：失败后视图才有东西可核对、可重发、可放弃。
        settledAttachmentPaths = []
        let pending: PendingSend
        if let queuedRequest {
            // The durable queue reservation is the one authoritative request
            // boundary. Copy it exactly instead of resampling mutable history.
            guard let reserved = PendingSend(queuedTurn: queuedRequest) else {
                submitting = false
                outboxStorageHealth = .degraded(reason: "queue-record-incomplete")
                pauseQueueForRecovery()
                error = "发送记录不完整，本次未发送。"
                return SubmitResult(accepted: false, completed: false)
            }
            pending = reserved
        } else {
            // A disconnected stream may be declared finished only if a new
            // user row AND an assistant answer appear after this boundary.
            pending = PendingSend(
                id: pendingID, text: text, attachments: attachments,
                composerText: composerText, historyEnd: confirmedHistoryEnd,
                knownIDs: Set(buffer.messages.map(\.id)), createdAt: startedAt,
                origin: origin, submissionKey: submissionKey,
                reasoningEffort: effort)
        }
        guard preparePendingSubmission(pending).succeeded else {
            submitting = false
            // 同样没发出：PendingSend 已经在内存里（hasPendingSend 自会挡发送），
            // 这里锁的是「写不进盘」这件事。
            outboxStorageHealth = .degraded(reason: "pending-save-failed")
            error = "发送记录保存失败，本次未发送。请检查本地存储后重试。"
            return SubmitResult(accepted: false, completed: false)
        }
        // Publish the network-in-flight state only after the exact PendingSend
        // and the queue reservation are both durable. Restore treats a
        // reservation without PendingSend as uncertain and reconstructs it
        // from the immutable key/boundary, never as a fresh POST.
        if let queuedTurnID,
           let index = queuedTurns.firstIndex(where: {
               $0.id == queuedTurnID && $0.submittedAt == pending.createdAt &&
                   $0.submissionKey == pending.submissionKey && $0.steerRunID == nil
           }), queuedTurns[index].delivery != .submitting {
            var next = queuedTurns
            next[index].delivery = .submitting
            guard commitQueueMutation(next) else {
                submitting = false
                outboxStorageHealth = .degraded(reason: "submission-record-incomplete")
                pauseQueueForRecovery()
                error = "发送记录保存失败，本次未发送。请检查本地存储后重试。"
                return SubmitResult(accepted: false, completed: false)
            }
        }
        // 只有系统补的占位才标记：用户手打同样文字时 origin 是 .userInput，不产生记录。
        if pending.origin == .systemPlaceholder {
            ChatAttachmentPlaceholderStore.shared.rememberLocal(
                scope: displayScope, sessionID: sessionID, id: pendingID)
            placeholderCandidates.append(PlaceholderCandidate(
                localID: pending.id, historyEnd: pending.historyEnd,
                knownIDs: pending.knownIDs, text: pending.text,
                attachmentPaths: Set(pending.attachments.map(\.path))))
            if placeholderCandidates.count > 8 {
                placeholderCandidates.removeFirst(placeholderCandidates.count - 8)
            }
        }
        pendingAbsent = false
        var turn = ChatTranscript()
        turn.messages = buffer.messages + [ChatMessage(id:pending.id,role:"user",content:pending.text,
                                                       timestamp:pending.createdAt,sourceIndex:nil,
                                                       attachmentPaths:pending.attachments.map(\.path),
                                                       delivery:.submitting)]
        turn.tools = buffer.tools
        latestSubmissionFocus = ChatTurnFocusProof(
            localID: pending.id, historyEnd: pending.historyEnd,
            knownIDs: pending.knownIDs, text: pending.text,
            attachmentPaths: Set(pending.attachments.map(\.path)))
        buffer = turn
        flush()
        // 关键：**不在 POST 前清 draft**。draft 的 didSet 会落盘到 draftStore，
        // 进程若在发送中被杀，重启后仍能从 draftStore 恢复正文；只有 POST
        // 成功受理后才清（见下方两处 originalDraft 分支）。
        recordRuntimeLog(.info, "send",
            "post start chars=\(pending.text.count) attachments=\(pending.attachments.count) origin=\(pending.origin == .systemPlaceholder ? "placeholder" : "input")")
        do {
            // 事实：POST 即将离开设备。key 为空表示这个后端不携带幂等身份
            // （`submissionKey` 为 nil），此类发送本来就没有可重放的身份。
            let received: AdmittedRunReceipt
            if queuedTurnID != nil {
                received = try await api.startAdmittedNativeTurn(
                    sessionID: sessionID, text: pending.text,
                    attachments: pending.attachments,
                    reasoningEffort: pending.reasoningEffort,
                    submissionKey: pending.submissionKey,
                    replayingSince: replayingSince,
                    isCurrent: { [weak self] in
                        guard let self else { return false }
                        return !self.runtimeRetired && !self.suspended && self.revision == generation
                            && self.pendingSend?.id == pendingID
                    })
            } else {
                let runID = try await api.startNativeTurn(
                    sessionID: sessionID, text: pending.text,
                    attachments: pending.attachments,
                    reasoningEffort: pending.reasoningEffort,
                    submissionKey: pending.submissionKey)
                received = AdmittedRunReceipt(runID: runID)
            }
            let active = received.runID
            // 事实：服务端已受理并给出权威 run id。200 与 202 replay 在这里
            // 汇合，`Idempotency-Replayed` 不改变「已受理」这个事实。
            // A non-cooperative HTTP completion can arrive after a different
            // session/authentication phase has taken ownership. Never publish
            // its bubble, draft, stream ID or terminal phase into that newer UI.
            // Return not-accepted to the queue owner: it must retain an
            // uncertain durable row, even when the old server accepted POST.
            // Manual sends keep their pre-POST PendingSend for GET-only review.
            if runtimeRetired || (generation != revision &&
               (!submitting || pendingSend?.id != pendingID)) {
                recordRuntimeLog(.warning, "send",
                    "retired POST success retained for read-only reconciliation")
                return SubmitResult(accepted: false, completed: true)
            }
            noteRunRecoveryState()
            recordRuntimeLog(.info, "send",
                "post accepted session=\(received.sessionVerified ? "verified" : "awaiting-status")")
            // Persist a separate accepted-run receipt before discarding the
            // original PendingSend. A crash between these writes is safe:
            // at least one durable record still requires GET reconciliation.
            let acceptedRecoverySaved = rememberAcceptedTurn(
                runID: active, text: pending.text,
                attachments: pending.attachments, knownIDs: pending.knownIDs)
            if let originalDraft { clearOriginalDraft(originalDraft) }
            setDelivery(.accepted, for: pending.id)
            // Keep the original PendingSend when persisting its replacement
            // failed: this POST was accepted, so an automatic retry is unsafe.
            if acceptedRecoverySaved, let receipt = activeTurnRecovery,
               settleAcceptedReceipt(receipt) {
                // Durable queue removal (if any) and pending retirement succeeded.
            } else {
                // 服务端已受理，只是 receipt / 队列行没能结算掉。这里必须是
                // acceptedUnretired：写成 `.none` 就等于放行重发同一条消息。
                submissionDisposition = .acceptedUnretired
                pauseQueueForRecovery()
                notice = "服务端已接收消息，但本地记录未能保存。请勿重发，稍后同步。"
            }
            settleAcceptedAttachments(pending.attachments.map(\.path))
            pendingAbsent = false

            guard generation == revision else {
                submitting = false
                streamID = received.sessionVerified ? active : nil
                observedRun.observe(received.sessionVerified ? .active(runID: active) : .unknown(runID: active))
                flush()
                // Session was switched while POST was in flight. Only
                // reconcile its result; do not attach an old stream to a new UI.
                let shouldResume = resumeRequested || !suspended
                resumeRequested = false
                if shouldResume { await load(silent: true, preserveLoadedOlder: true) }
                else if received.sessionVerified { streamActivity = .streaming(connected: false) }
                return SubmitResult(accepted: true, completed: true)
            }
            resumeRequested = false
            submitting = false
            resumeAcceptedSubmission(received)
            return SubmitResult(accepted: true, completed: true)
        } catch {
            // POST 失败时页面可能已经切走/刷新：失配就只做本地收尾，
            // 不把旧请求的 error/draft/notice 写回新会话的状态。
            guard !runtimeRetired else { return SubmitResult(accepted: false, completed: true) }
            guard generation == revision else {
                // A different phase or submission must never be reset by an
                // old failure. The durable pending record stays fail-closed.
                if submitting && pendingSend?.id == pendingID {
                    submitting = false
                }
                return SubmitResult(accepted: false, completed: true)
            }
            // 事实：这次 POST 在传输层失败，服务端是否受理无人知道。只观察。
            // 错误分类不能证明服务端明确拒绝还是已经受理，因此这里不把任何
            // 失败类别转换成自动重发权限。
            self.error = HermesErrorPresentation.userMessage(for: error)
            recordRuntimeLog(.error, "send", "post fail category=\(Self.runtimeErrorCategory(error))")
            // A key alone is not proof of durable server-side idempotency.
            // Keep the original durable transaction for read-only recovery.
            // The old retry path also bypassed the accepted-receipt handoff.
            // Do not submit again until a verified protocol can safely recover it.
            // POST 结果不明：退回静止态，用 pending 锁住发送。
            // 不保留 `.submitting`——那会让界面永远停在「正在发送…」。
            //
            // 这里只写 `pending`，不写 `historyFresh`：错误的类型看起来像「读失败」，
            // 但它断言的是「服务端可能已经执行了这轮工具调用」。按错误类型归到历史
            // 新鲜度会立刻放开 canSend，用户重发即重复执行。
            // 明确被拒（400/401）仍保留原提交证据，不推断远端已受理或缺席。
            // 而 401 不能证明这次 POST 没被受理（见 handleAuthenticationFailure），
            // 409 更是服务端已换会话、POST 其实已生效。宁可多锁一次会话，
            // 也不在这里引入任何可重发路径。
            submitting = false
            submissionDisposition = .awaitingDecision
            setDelivery(.unconfirmed, for:pending.id)
            flush()
            // 供用户直接重发：不覆盖等待期间新输入的内容。
            if draft.isEmpty, let originalDraft {
                if let store = draftStore {
                    let current = store.loadDraftResult()
                    if current.result.succeeded && current.value.isEmpty { draft = originalDraft }
                } else { draft = originalDraft }
            }
            if handleAuthenticationFailure(error) {
                return SubmitResult(accepted: false, completed: true)
            }
            notice = "暂时无法确认消息是否送达，草稿和附件已保留，正在自动同步。"
            scheduleAutomaticReconciliation()
            if resumeRequested { resumeRequested = false; await load(silent: true, preserveLoadedOlder: true) }
        }
        return SubmitResult(accepted: false, completed: true)
    }

    /// 最后一条尚未确认送达的本地用户气泡 id；视图据此显示三态并提供核对入口。
    /// 读 buffer 而不是 transcript，避免 40ms 发布节流造成短暂的不同步。
    func pendingUserMessageID() -> String? {
        buffer.messages.last(where: { $0.delivery != .confirmed })?.id
    }

    /// 核对成功后丢弃本地占位气泡；只影响内存里的本地行，不触碰服务端历史。
    func discardPendingMessage(id: String) {
        guard let index = buffer.messages.firstIndex(where: { $0.id == id }) else { return }
        ChatAttachmentPlaceholderStore.shared.forgetLocal(
            scope: displayScope, sessionID: sessionID, id: id)
        buffer.messages.remove(at: index)
        flush()
    }

    /// A GET refresh settles against this POST's original history boundary and
    /// attachment refs. It never sends a POST and never matches an older echo.
    func reconcilePending() async -> PendingReconcileResult {
        guard let pending = pendingSend else { return .failed }
        guard !runtimeRetired, !stopping, !loading, !syncing, !reconciling, !submitting else { return .failed }
        // 核对期间必须置位：视图的 pendingBusy 读它来禁用「核对/重发/放弃」。
        // silent 刷新不会设 loading，不置这个标志时三个按钮看起来都可用，
        // 连点会并发发起多个 GET。
        // 核对不是相位，而是与相位正交的事实：这次 GET 自己会走 `.syncing`，
        // 「核对中」与「同步中」必须同时成立。
        reconciling = true
        pendingAbsent = false
        // 核对窗口（可能跨多次 await）内禁止并发发送：这里绝不能只记历史新鲜度，
        // 否则用户或自动 flush 会把同一笔尚未结算的 POST 再发一次。
        submissionDisposition = .reconciling
        // 同 prepareQueuedTurnForRetry：窗口关闭时必须结清。
        // `reconcilePending` 有多条提前 return（`pendingSend == nil`、
        // `pendingAbsent`、`pendingDeliveryIsVerified`），它们都不会走到末尾的
        // 赋值点，`applySnapshot` 又特意不清 `.reconciling`。
        defer {
            reconciling = false
            if submissionDisposition == .reconciling {
                // 同上：GET 失败时 pendingSend 仍在，这一笔依然「结果未知」。
                submissionDisposition = pendingSend == nil ? .none : .awaitingDecision
            }
        }
        latestRecoverySnapshot = nil
        // A-07：这个 GET 归核对流程所有，必须允许在 reconciling 置位期间执行，
        // 且不能再让 refresh() 把标志抹掉（resetReconciling: false）。
        await refresh(silent: true, preserveLoadedOlder: true, resetReconciling: false)
        guard !Task.isCancelled, error == nil else { return .failed }
        if pendingSend == nil { return .delivered }
        guard pendingSend?.id == pending.id else { return .failed }
        if pendingAbsent { return .absent }
        if pendingDeliveryIsVerified {
            notice = "历史已确认消息送达；请在服务端确认任务结束后恢复原会话。"
            return .failed
        }

        // If the latest page does not cover the pre-POST boundary, read back
        // through contiguous raw history indexes. These GETs never send a turn.
        guard let historyEnd = pending.historyEnd,
              let latest = latestRecoverySnapshot,
              latest.sessionID == sessionID, !latest.readOnly,
              latest.activeRunEvidence == .absent,
              latest.olderOffset > historyEnd else { return .failed }
        let generation = revision
        if pendingHistoryWalk?.ownerID != pending.id ||
            pendingHistoryWalk?.boundary != historyEnd ||
            pendingHistoryWalk?.knownIDs != pending.knownIDs ||
            pendingHistoryWalk?.text != pending.text ||
            pendingHistoryWalk?.attachmentPaths != Set(pending.attachments.map(\.path)) ||
            pendingHistoryWalk?.matchesHead(latest) != true {
            pendingHistoryWalk = RecoveryHistoryWalk(ownerID: pending.id, boundary: historyEnd,
                knownIDs: pending.knownIDs, text: pending.text,
                attachmentPaths: Set(pending.attachments.map(\.path)), head: latest)
        }
        guard var walk = pendingHistoryWalk else { return .failed }
        for _ in 0..<max(1, recoveryPagesPerPass) where !walk.complete {
            guard !Task.isCancelled, generation == revision,
                  pendingSend?.id == pending.id, !suspended else { return .failed }
            let cursor = walk.cursor
            do {
                let older = try await api.readHistoryPage(sessionID: sessionID, before: cursor)
                guard generation == revision, pendingSend?.id == pending.id,
                      !Task.isCancelled, !suspended,
                      older.sessionID == sessionID, !older.readOnly,
                      (api.separatesRunAndHistory || older.activeRunEvidence == .absent),
                      older.rawMessageEndIndex == cursor,
                      older.olderOffset < cursor else { pendingHistoryWalk = nil; return .failed }
                guard (api.separatesRunAndHistory ? walk.appendContentPage(older) : walk.append(older)) else { pendingHistoryWalk = nil; return .failed }
                pendingHistoryWalk = walk
            } catch {
                if handleAuthenticationFailure(error) { return .failed }
                if HistoryLoadFailure.classify(error) != .transient { pendingHistoryWalk = nil }
                notice = "较早的消息暂时无法同步，已保留发送记录，不会自动重发。"
                return .failed
            }
        }
        guard walk.complete else { return .failed }
        let rawDecision: PendingReconcileResult = walk.provesPendingDelivery ? .delivered :
            (walk.provesPendingAbsence ? .absent : .failed)
        guard rawDecision != .failed else { return .failed }
        if pending.submissionKey != nil && rawDecision == .absent { return .failed }
        let decision = rawDecision
        do {
            let current = try await readDeliveryEvidenceHead()
            guard generation == revision, pendingSend?.id == pending.id,
                  !Task.isCancelled, !suspended,
                  current.sessionID == sessionID, !current.readOnly,
                  current.activeRunEvidence == .absent,
                  walk.matchesHead(current) else {
                pendingHistoryWalk = nil
                notice = "同步期间消息发生变化，已保留原消息，请稍后重试。"
                return .failed
            }
        } catch {
            if handleAuthenticationFailure(error) { return .failed }
            return .failed
        }
        if pending.submissionKey != nil {
            // A durable keyed admission with a lost response still lacks a
            // Run identity. Keep delivery proof separate from execution.
            notice = "历史已确认消息送达；请在服务端确认任务结束后恢复原会话。"
            return .failed
        }
        pendingHistoryWalk = nil
        if decision == .delivered {
            guard acknowledgeDeliveredQueuedTurn(matching: pending) else {
                // 历史已证实送达，只是队列行删不掉（写失败 / key 不匹配）。
                // 这不是「投递未知」，但同样不能放行：行还在，重试会再 POST。
                submissionDisposition = .acceptedUnretired
                return .failed
            }
            guard clearPendingSend(expectedID: pending.id) else { return .failed }
            buffer.messages.removeAll { $0.id == pending.id }
            settleAcceptedAttachments(pending.attachments.map(\.path))
            if pending.queuedTurnID == nil { clearOriginalDraft(pending.composerText) }
            notice = "已从完整历史确认消息送达；没有重新提交。"
            submissionDisposition = .none
            pendingAbsent = false
        } else {
            // A proven absence enables only explicit user choice, never POST.
            pendingAbsent = true
            // 全文件唯一「服务端权威证明这条没送到」的地方：只有这个状态允许重发。
            submissionDisposition = .absent
            notice = "未找到这条消息，可自行决定是否重试。"
        }
        flush()
        return decision
    }

    /// Positive absence grants an ordinary resend. An ambiguous keyed POST is
    /// different: the exact same request may be replayed because the server
    /// owns the durable idempotency reservation and returns the original Run.
    func resendPending() async -> Bool {
        guard canResendPending, let pending = pendingSend else { return false }
        if !pendingAbsent {
            return await replayKeyedPending(pending, automatic: false)
        }
        if let id = pending.queuedTurnID {
            guard queuedTurns.contains(where: { $0.id == id }) else {
                error = "原队列消息已变化，请在恢复中心同步后处理。"
                return false
            }
            return await dispatchSelectedQueuedTurn(id: id)
        }
        // Upgrade a legacy direct-send receipt to the same durable Outbox
        // dispatcher used by every new message. Write the successor first:
        // interruption before retiring the old receipt must never lose text.
        let retryID = "legacy-retry-" + pending.id
        let retry = ChatQueuedTurn(id: retryID, text: pending.text,
            attachments: pending.attachments, composerText: pending.composerText,
            origin: pending.origin, automaticAfterStreamID: nil,
            submissionKey: api.carriesRunSubmissionIdentity ? RunSubmissionIdentity.make() : nil,
            admittedAt: pending.createdAt, admittedReasoningEffort: pending.reasoningEffort)
        if let existing = queuedTurns.first(where: { $0.id == retryID }) {
            // A prior interrupted migration owns this exact row. Never
            // create a second admission or change the frozen request.
            guard queuedTurns.first?.id == retryID, existing.isUnsubmittedAdmission,
                  existing.text == retry.text, existing.attachments == retry.attachments,
                  existing.composerText == retry.composerText, existing.origin == retry.origin,
                  existing.admittedAt == retry.admittedAt,
                  existing.admittedReasoningEffort == retry.admittedReasoningEffort else { return false }
        } else {
            guard queuedTurns.first.map({ $0.isWaiting }) ?? true,
                  commitQueueMutation([retry] + queuedTurns) else { return false }
        }
        guard clearPendingSend(expectedID: pending.id) else { return false }
        submissionDisposition = .none
        buffer.messages.removeAll { $0.id == pending.id }
        ChatAttachmentPlaceholderStore.shared.forgetLocal(
            scope: displayScope, sessionID: sessionID, id: pending.id)
        clearOriginalDraft(pending.composerText)
        flush()
        return await flushQueuedIfNeeded(expectedTurnID: retryID)
    }

    /// Automatic recovery performs at most one durable replay for this exact
    /// request. Capability, retention, row identity and the full payload are
    /// revalidated immediately before POST.
    func attemptAutomaticKeyedPendingReplay() async -> Bool {
        guard let pending = pendingSend,
              let row = exactKeyedReplayTurn(for: pending),
              row.keyedReplayAttempts == nil else { return false }
        return await replayKeyedPending(pending, automatic: true)
    }

    private func replayKeyedPending(_ pending: PendingSend, automatic: Bool) async -> Bool {
        guard !runtimeRetired, !recoveryOnly, !suspended, !stopping,
              !loading, !syncing, !reconciling, !submitting, dispatchIdle,
              let row = exactKeyedReplayTurn(for: pending),
              queuedTurns.first?.id == row.id,
              let key = pending.submissionKey, RunSubmissionIdentity.valid(key) else {
            return false
        }
        reconciling = true
        defer {
            reconciling = false
            if needsAutomaticReconciliation {
                scheduleAutomaticReconciliation()
            }
        }
        let priorAttempts = row.keyedReplayAttempts ?? 0
        guard priorAttempts < (automatic ? 1 : 2) else {
            if !automatic {
                notice = "这条消息已按原提交标识重试过；服务端仍未返回结果，请延后同步状态。"
            }
            return false
        }
        let capabilities: RunRecoveryCapabilities?
        do {
            capabilities = try await api.runRecoveryCapabilities()
        } catch {
            if handleAuthenticationFailure(error) { return false }
            if !automatic { notice = "暂时无法确认服务端是否支持安全重试，消息仍已保存。" }
            return false
        }
        guard let capabilities, capabilities.idempotencySupported,
              let retention = capabilities.durableStatusRetentionSeconds,
              retention > 0 else {
            if !automatic {
                notice = "服务端未声明持久幂等，消息已保留，不会重复提交。"
            }
            return false
        }
        let age = Date().timeIntervalSince1970 - pending.createdAt
        let margin = 300.0
        guard age >= 0, age + margin < Double(retention) else {
            if !automatic { notice = "原提交键可能已超过服务端保留期，未重复提交。" }
            return false
        }
        guard !runtimeRetired, !suspended, !stopping,
              pendingSend == pending,
              let current = exactKeyedReplayTurn(for: pending),
              current == row, queuedTurns.first?.id == row.id else { return false }

        let nextAttempt = priorAttempts + 1
        var next = queuedTurns
        guard let index = next.firstIndex(where: { $0.id == row.id }) else { return false }
        next[index].keyedReplayAttempts = nextAttempt
        next[index].delivery = .submitting
        next[index].automaticAfterStreamID = nil
        guard commitQueueMutation(next) else { return false }

        let slashCommand = row.attachments.isEmpty ? ChatSlashCommand.parse(row.text) : nil
        let result = await submitQueued(text: row.text, attachments: row.attachments,
            composerText: row.composerText, origin: row.origin,
            slashCommand: slashCommand, queuedTurnID: row.id, replayingSince: pending.createdAt)
        if result.accepted { return true }
        if queuedTurns.contains(where: { $0.id == row.id }) {
            _ = messageOutbox.markingUncertain(id: row.id).map(commitQueueMutation)
        }
        return false
    }

    /// 放弃这条待核对消息：只清本地占位与待核对状态，不触碰服务端历史。
    func discardPending(restoreDraft: Bool = true) {
        // 提交中不收尾：此时 pendingSend 已是新一次发送的快照。
        guard !submitting, !loading, !syncing, !reconciling, let pending = pendingSend else { return }
        let stillUncertain = !pendingAbsent
        if !stillUncertain {
            guard clearPendingSend(expectedID: pending.id) else { return }
        }
        ChatAttachmentPlaceholderStore.shared.forgetLocal(
            scope: displayScope, sessionID: sessionID, id: pending.id)
        buffer.messages.removeAll { $0.id == pending.id }
        // 放弃时若核对还没证明后台不存在，锁必须留在 `pending` 上：此时
        // `pendingSend` 被标记 hidden 但仍藏着证据，界面看起来 idle + 空队列，
        // 解锁就等于允许重发一条可能已在服务端执行的消息。
        let retainedPending: OutboxDeliveryDisposition = stillUncertain ? .awaitingDecision : .none
        submissionDisposition = retainedPending
        pendingAbsent = false
        if stillUncertain {
            var retained = pending
            retained.hiddenFromTranscript = true
            _ = preparePendingSubmission(retained)
        }
        // 原文回填只填空输入框，不覆盖等待期间的新输入；附件占位不是用户文本。
        if restoreDraft, pending.queuedTurnID == nil,
           draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !pending.composerText.isEmpty {
            draft = pending.composerText
        }
        notice = stillUncertain ? "已隐藏本地未确认消息，暂不能确认是否送达，请同步后再发送。" : nil
        flush()
    }

    private func setDelivery(_ delivery: ChatDeliveryState, for id: String) {
        guard let index = buffer.messages.firstIndex(where: { $0.id == id }) else { return }
        buffer.messages[index].delivery = delivery
    }

}
