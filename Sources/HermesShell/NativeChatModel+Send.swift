import Foundation

extension NativeChatModel {
    @discardableResult
    func acceptMessage(attachments: [ChatAttachmentPayload] = [],
                       localAttachments: PersistedAttachmentBatch? = nil) async -> Bool {
        return admitMessage(attachments: attachments, localAttachments: localAttachments)
    }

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
            failClosedOutboxEntryAfterPersistenceFailure(id: id)
        }
        pauseQueueForRecovery()
    }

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

    private func scheduleCapacityRetry() {
        capacityRetryTask?.cancel()
        guard !runtimeRetired, !queueUserPaused,
              queuedTurns.contains(where: { $0.isUnsubmittedAdmission }) else { return }
        capacityRetryAttempt = min(capacityRetryAttempt + 1, 6)
        let seconds = min(30, 1 << max(0, capacityRetryAttempt - 1))
        let ticket = UUID()
        capacityRetryTicket = ticket
        capacityRetryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000) }
            catch { return }
            guard let self, self.capacityRetryTicket == ticket,
                  !self.runtimeRetired, !self.suspended, !self.queueUserPaused else { return }
            self.capacityRetryTask = nil
            self.capacityRetryTicket = nil
            self.requestOutboxDispatch()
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
    @discardableResult
    func send(attachments: [ChatAttachmentPayload] = []) async -> Bool {
        guard canAcceptMessage else { return false }
        let originalDraft = draft
        guard !sendingWhileRunning,
              !submitting || pendingSend?.composerText != originalDraft else { return false }
        let typed = originalDraft.trimmingCharacters(in:.whitespacesAndNewlines)
        let origin: ChatSendOrigin = typed.isEmpty && !attachments.isEmpty ? .systemPlaceholder : .userInput
        let text = typed.isEmpty ? (attachments.isEmpty ? "" : Self.attachmentOnlyText) : typed
        guard !text.isEmpty else { return false }
        let slashCommand = attachments.isEmpty ? ChatSlashCommand.parse(text) : nil
        if running, canSendWhileRunning {
            return await sendWhileRunning(text: text, attachments: attachments,
                                          composerText: originalDraft, origin: origin,
                                          slashCommand: slashCommand)
        }
        if !canSend || !queuedTurns.isEmpty || queueUserPaused {
            let accepted = enqueue(text: text, attachments: attachments,
                                   composerText: originalDraft, origin: origin,
                                   notice: "消息已保存，等待发送。")
            if accepted && canSend && !queueAutomaticDispatchPaused && queuedTurns.first?.automaticAfterStreamID == nil {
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

    private func sendWhileRunning(text: String, attachments: [ChatAttachmentPayload],
                                 composerText: String, origin: ChatSendOrigin,
                                 slashCommand: ChatSlashCommand.Match? = nil) async -> Bool {
        switch sendMode {
        case .steer:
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
        flush()
        return true
    }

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
            notice = "已发送引导，本轮回复继续。"
            recordRuntimeLog(.info, "send", "steer ok")
            return true
        } catch {
            guard generation == revision, !suspended, !Task.isCancelled else { return false }
            if handleAuthenticationFailure(error) { return false }
            let failure = HermesErrorPresentation.userMessage(for: error)
            self.error = failure
            notice = "暂时无法确认补充消息是否送达，已保留草稿。"
            recordRuntimeLog(.error, "send", "steer fail category=\(Self.runtimeErrorCategory(error))")
            return false
        }
    }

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
        guard let submission = messageOutbox.preparingSubmission(id: queued.id,
                  historyEnd: confirmedHistoryEnd, knownIDs: Self.recoveryKnownIDs(in: buffer.messages),
                  carriesSubmissionKey: api.carriesRunSubmissionIdentity),
              commitQueueMutation(submission.entries) else {
            error = "无法安全保存待发送状态，未向服务器提交。请修复本地存储后重试。"
            return false
        }
        let slashCommand = queued.attachments.isEmpty ? ChatSlashCommand.parse(queued.text) : nil
        let result = await submitQueued(text: queued.text, attachments: queued.attachments,
                                        composerText: queued.composerText, origin: queued.origin,
                                        slashCommand: slashCommand, queuedTurnID: queued.id)
        guard !runtimeRetired else { return false }
        if result.accepted {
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

    private func retryQueuedTurn(id: String, allowSubmitting: Bool = false) -> Bool {
        guard queuedTurns.first?.id == id,
              allowSubmitting || queuedTurns.first?.delivery != .submitting,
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
            error = "还有一条消息尚未确认送达，请先处理那条消息。"
            return false
        } else {
            let original = queuedTurns[0]
            guard original.hasRecoveryEvidence, let historyEnd = original.historyEnd else {
                error = "这条消息来自旧版本，暂时无法确认是否送达，请同步后再决定如何处理。"
                return false
            }
            reconciling = true
            submissionDisposition = .reconciling
            defer {
                reconciling = false
                if submissionDisposition == .reconciling {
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
                    observedRun.observe(.unknown(runID: activeTurnRecovery?.runID))
                    return false
                }
                switch decision {
                case .delivered:
                    guard queuedTurns.first?.id == id else { return false }
                    var next = queuedTurns
                    next.removeFirst()
                    guard commitQueueMutation(next) else {
                        submissionDisposition = .acceptedUnretired
                        return false
                    }
                    submissionDisposition = .none
                    error = nil
                    notice = "已确认这条消息此前送达；队列记录已清除，不会重复发送。"
                    return false
                case .absent:
                    submissionDisposition = .none
                case .failed:
                    submissionDisposition = .awaitingDecision
                    error = "上一条待发送消息可能已经送达，暂不重复提交。新消息可继续保存。"
                    return false
                }
            } catch {
                guard stillOwnsProof() else { return false }
                if handleAuthenticationFailure(error) { return false }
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
        if !paused && !uncertain && activeTurnRecovery == nil {
            queueRecoveryPaused = false
        }
        if !queueAutomaticDispatchPaused {
            if running, let active = streamID, !queuedTurns.isEmpty {
                if queuedTurns[0].automaticAfterStreamID == nil {
                    var next = queuedTurns
                    next[0].automaticAfterStreamID = active
                    _ = commitQueueMutation(next)
                }
            } else if !running, !queuedTurns.isEmpty {
                Task { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    await self.flushQueuedIfNeeded()
                }
            }
        }
        recordRuntimeLog(.info, "send",
            paused ? "queue auto-dispatch paused" : "queue auto-dispatch resumed")
    }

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

    @discardableResult
    func retryQueuePersistence() -> LocalStoreWriteResult {
        guard !runtimeRetired, !queueRecoveryUnreadable, !pendingRecoveryUnreadable else {
            return .failed(.corruptFile)
        }
        let repaired = repairOutboxPersistence()
        guard repaired.pending.succeeded else {
            recordLocalWrite(repaired.pending, record: .pendingSend)
            return repaired.pending
        }
        let result = repaired.queue
        guard result.succeeded else {
            recordLocalWrite(result, record: .queuedTurns)
            return result
        }
        recordSuccessfulLocalWrite(record: .queuedTurns)
        recordSuccessfulLocalWrite(record: .pendingSend)
        if let failure = repaired.repairedPendingFailure {
            pendingRecoveryUnreadable = true
            recordLocalIssue(.pendingSend,
                failure: repaired.pendingUnreadableFailure ?? failure)
        }
        if let failure = repaired.repairedAcceptedFailure {
            activeRecoveryUnreadable = true
            recordLocalIssue(.activeRun,
                failure: repaired.acceptedUnreadableFailure ?? failure)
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
        submitting = true
        if case .settled = observedRun { observedRun = .none }
        lastFinalizedRecord = nil
        if let cleared = draftStore?.saveRunOutcome(nil) {
            if cleared.succeeded { recordSuccessfulLocalWrite(record: .runOutcome) }
            else { recordLocalWrite(cleared, record: .runOutcome) }
        }
        error = nil
        notice = slashCommand.flatMap(ChatSlashCommand.submissionNotice(for:))
        pendingSlashCommand = slashCommand
        lastEventID = nil
        let submissionKey: String?
        if api.carriesRunSubmissionIdentity {
            if queuedTurnID != nil {
                guard let key = queuedRequest?.submissionKey,
                      RunSubmissionIdentity.valid(key) else {
                    submitting = false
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
        settledAttachmentPaths = []
        let pending: PendingSend
        if let queuedRequest {
            guard let reserved = PendingSend(queuedTurn: queuedRequest) else {
                submitting = false
                outboxStorageHealth = .degraded(reason: "queue-record-incomplete")
                pauseQueueForRecovery()
                error = "发送记录不完整，本次未发送。"
                return SubmitResult(accepted: false, completed: false)
            }
            pending = reserved
        } else {
            pending = PendingSend(
                id: pendingID, text: text, attachments: attachments,
                composerText: composerText, historyEnd: confirmedHistoryEnd,
                knownIDs: Set(buffer.messages.map(\.id)), createdAt: startedAt,
                origin: origin, submissionKey: submissionKey,
                reasoningEffort: effort)
        }
        guard preparePendingSubmission(pending).succeeded else {
            submitting = false
            outboxStorageHealth = .degraded(reason: "pending-save-failed")
            error = "发送记录保存失败，本次未发送。请检查本地存储后重试。"
            return SubmitResult(accepted: false, completed: false)
        }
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
        recordRuntimeLog(.info, "send",
            "post start chars=\(pending.text.count) attachments=\(pending.attachments.count) origin=\(pending.origin == .systemPlaceholder ? "placeholder" : "input")")
        do {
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
            capacityRetryAttempt = 0
            capacityRetryTask?.cancel()
            capacityRetryTask = nil
            capacityRetryTicket = nil
            if runtimeRetired {
                recordRuntimeLog(.warning, "send",
                    "retired POST success retained for read-only reconciliation")
                return SubmitResult(accepted: false, completed: true)
            }
            noteRunRecoveryState()
            recordRuntimeLog(.info, "send",
                "post accepted session=\(received.sessionVerified ? "verified" : "awaiting-status")")
            let acceptedRecoverySaved = rememberAcceptedTurn(
                runID: active, text: pending.text,
                attachments: pending.attachments, knownIDs: pending.knownIDs,
                pendingSend: pending, command: slashCommand)
            if let originalDraft { clearOriginalDraft(originalDraft) }
            setDelivery(.accepted, for: pending.id)
            if acceptedRecoverySaved, let receipt = activeTurnRecovery,
               settleAcceptedReceipt(receipt) {
            } else {
                submissionDisposition = .acceptedUnretired
                pauseQueueForRecovery()
                notice = "服务端已接收消息，但本地记录未能保存。请勿重发，稍后同步。"
            }
            settleAcceptedAttachments(pending.attachments.map(\.path))
            pendingAbsent = false

            if generation != revision {
                if submitting && pendingSend?.id == pendingID {
                    submitting = false
                }
                flush()
                let shouldResume = resumeRequested || (!suspended && !authenticationRequired)
                resumeRequested = false
                if shouldResume { await load(silent: true, preserveLoadedOlder: true) }
                return SubmitResult(accepted: acceptedRecoverySaved, completed: true)
            }
            resumeRequested = false
            submitting = false
            resumeAcceptedSubmission(received)
            return SubmitResult(accepted: true, completed: true)
        } catch {
            guard !runtimeRetired else { return SubmitResult(accepted: false, completed: true) }
            guard generation == revision else {
                if submitting && pendingSend?.id == pendingID {
                    submitting = false
                }
                return SubmitResult(accepted: false, completed: true)
            }
            if api.definitivelyRefusedSubmission(after: error) {
                submitting = false
                let pendingCleared = clearPendingSend(expectedID: pending.id)
                var queueReset = true
                if pendingCleared, let queuedTurnID {
                    queueReset = retryQueuedTurn(id: queuedTurnID, allowSubmitting: true)
                    if !queueReset { pauseQueueForRecovery() }
                }
                if pendingCleared && queueReset {
                    submissionDisposition = .none
                    pendingAbsent = false
                    clearRecoveryPauseAfterQueueProof()
                    if let status = (error as? HTTPStatusProviding)?.httpStatusHint,
                       status == 409 || status == 429 {
                        scheduleCapacityRetry()
                    }
                }
                setDelivery(.unconfirmed, for: pending.id)
                let message = HermesErrorPresentation.userMessage(for: error)
                self.error = message
                notice = pendingCleared && queueReset
                    ? "服务端未接收这条消息，原文已保留在待发送队列。"
                    : "服务端未接收这条消息，本地待发送记录也未能完整更新。"
                recordRuntimeLog(.error, "send",
                    "post refused category=\(Self.runtimeErrorCategory(error))")
                _ = handleAuthenticationFailure(error)
                flush()
                return SubmitResult(accepted: false, completed: true)
            }
            self.error = HermesErrorPresentation.userMessage(for: error)
            recordRuntimeLog(.error, "send", "post fail category=\(Self.runtimeErrorCategory(error))")
            submitting = false
            submissionDisposition = .awaitingDecision
            setDelivery(.unconfirmed, for:pending.id)
            flush()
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

    func pendingUserMessageID() -> String? {
        buffer.messages.last(where: { $0.delivery != .confirmed })?.id
    }

    func reconcilePending() async -> PendingReconcileResult {
        guard let pending = pendingSend else { return .failed }
        guard !runtimeRetired, !stopping, !loading, !syncing, !reconciling, !submitting else { return .failed }
        reconciling = true
        pendingAbsent = false
        submissionDisposition = .reconciling
        defer {
            reconciling = false
            if submissionDisposition == .reconciling {
                submissionDisposition = pendingSend == nil ? .none : .awaitingDecision
            }
        }
        latestRecoverySnapshot = nil
        await refresh(silent: true, preserveLoadedOlder: true, resetReconciling: false)
        guard !Task.isCancelled, error == nil else { return .failed }
        if pendingSend == nil { return .delivered }
        guard pendingSend?.id == pending.id else { return .failed }
        if pendingAbsent { return .absent }
        if pendingDeliveryIsVerified {
            notice = "历史已确认消息送达；请在服务端确认任务结束后恢复原会话。"
            return .failed
        }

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
        let keyedDeliveryContent: [ChatSnapshot]?
        if pending.submissionKey != nil {
            do {
                keyedDeliveryContent = try await pendingDeliveryContent(
                    pending: pending, generation: generation)
            } catch {
                if handleAuthenticationFailure(error) { return .failed }
                notice = "暂时无法读取完整回复，已保留原消息和发送记录，不会重发。"
                return .failed
            }
            guard keyedDeliveryContent != nil else { return .failed }
        } else {
            keyedDeliveryContent = nil
        }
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
        pendingHistoryWalk = nil
        if decision == .delivered {
            guard acknowledgeDeliveredQueuedTurn(matching: pending) else {
                submissionDisposition = .acceptedUnretired
                return .failed
            }
            guard clearPendingSend(expectedID: pending.id) else { return .failed }
            buffer.messages.removeAll { $0.id == pending.id }
            settleAcceptedAttachments(pending.attachments.map(\.path))
            if pending.queuedTurnID == nil { clearOriginalDraft(pending.composerText) }
            if let pages = keyedDeliveryContent,
               let receipt = activeTurnRecovery,
               receipt.submissionKey == pending.submissionKey,
               let proof = receipt.historyContentSettlement(in: pages),
               archiveHistorySettledRun(receipt, pages: pages, proof: proof),
               clearAcceptedTurnRecovery() {
                notice = "已从完整历史确认消息和回复；原请求没有重新提交。"
            } else {
                notice = "已从完整历史确认消息送达；没有重新提交。"
            }
            submissionDisposition = .none
            pendingAbsent = false
        } else {
            pendingAbsent = true
            submissionDisposition = .absent
            notice = "未找到这条消息，可自行决定是否重试。"
        }
        flush()
        return decision
    }

    private func pendingDeliveryContent(
        pending: PendingSend, generation: UInt
    ) async throws -> [ChatSnapshot]? {
        guard let historyEnd = pending.historyEnd else { return nil }
        let head = try await api.readHistoryPage(sessionID: sessionID, before: nil)
        guard generation == revision, pendingSend?.id == pending.id,
              !Task.isCancelled, !suspended,
              head.sessionID == sessionID, !head.readOnly else { return nil }
        var progress = HistorySyncCoordinator.Progress()
        let covered = try await HistorySyncCoordinator.cover(head: head,
            earliest: historyEnd, progress: &progress, maxPages: 128) { id, before in
                try await api.readHistoryPage(sessionID: id, before: before)
            }
        guard generation == revision, pendingSend?.id == pending.id,
              !Task.isCancelled, !suspended else { return nil }
        let current = try await api.readHistoryPage(sessionID: sessionID, before: nil)
        guard current.sessionID == sessionID, !current.readOnly,
              current.olderOffset == head.olderOffset,
              current.rawMessageEndIndex == head.rawMessageEndIndex,
              current.messages == head.messages, current.tools == head.tools else {
            return nil
        }
        let pages = [covered]
        guard pending.deliveryEvidence(in: pages) == .delivered,
              let receipt = activeTurnRecovery,
              receipt.submissionKey == pending.submissionKey,
              receipt.historyEnd == pending.historyEnd,
              receipt.knownIDs == pending.knownIDs,
              receipt.text == pending.text,
              receipt.attachmentPaths == Set(pending.attachments.map(\.path)),
              receipt.historyContentSettlement(in: pages) != nil else { return nil }
        return pages
    }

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
        let retryID = "legacy-retry-" + pending.id
        let retry = ChatQueuedTurn(id: retryID, text: pending.text,
            attachments: pending.attachments, composerText: pending.composerText,
            origin: pending.origin, automaticAfterStreamID: nil,
            submissionKey: api.carriesRunSubmissionIdentity ? RunSubmissionIdentity.make() : nil,
            admittedAt: pending.createdAt, admittedReasoningEffort: pending.reasoningEffort)
        if let existing = queuedTurns.first(where: { $0.id == retryID }) {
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

    func discardPending(restoreDraft: Bool = true) {
        guard !submitting, !loading, !syncing, !reconciling, let pending = pendingSend else { return }
        let stillUncertain = !pendingAbsent
        if !stillUncertain {
            guard clearPendingSend(expectedID: pending.id) else { return }
        }
        ChatAttachmentPlaceholderStore.shared.forgetLocal(
            scope: displayScope, sessionID: sessionID, id: pending.id)
        buffer.messages.removeAll { $0.id == pending.id }
        let retainedPending: OutboxDeliveryDisposition = stillUncertain ? .awaitingDecision : .none
        submissionDisposition = retainedPending
        pendingAbsent = false
        if stillUncertain {
            var retained = pending
            retained.hiddenFromTranscript = true
            _ = preparePendingSubmission(retained)
        }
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
