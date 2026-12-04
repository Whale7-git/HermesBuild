import Foundation

extension NativeChatModel {
    var pendingControlsAreIncomplete: Bool {
        guard case .active(let runID) = observedRun else { return false }
        return incompletePendingControlsRunID == runID
    }

    private var incompletePendingControlsNotice: String {
        "暂时无法完整加载待处理的请求，原请求已保留，新消息可以先保存。"
    }

    var unknownResolutionRunID: String? {
        guard uncertain, !runtimeRetired, !suspended, !running, !stopping,
              !submitting, !loading, !syncing, !reconciling,
              !recoveryRecordsUnreadable else { return nil }
        return activeTurnRecovery?.runID ?? unavailableRunStatusID
    }

    func checkUnknownRunResolution() async throws -> UnknownRunResolutionOffer? {
        guard let runID = unknownResolutionRunID else { return nil }
        let generation = revision
        reconciling = true
        defer { if revision == generation { reconciling = false } }
        let offer = try await api.unknownRunResolutionOffer(sessionID: sessionID, runID: runID)
        guard !runtimeRetired, !suspended, !Task.isCancelled, revision == generation,
              offer?.sessionID == sessionID, offer?.runID == runID else { return nil }
        return offer
    }

    func confirmUnknownRunResolution(_ offer: UnknownRunResolutionOffer) async -> Bool {
        guard unknownResolutionRunID == offer.runID, offer.sessionID == sessionID else { return false }
        let generation = revision
        reconciling = true
        defer { if revision == generation { reconciling = false } }
        pauseQueueForRecovery()
        do {
            let result = try await api.resolveUnknownRun(offer)
            guard !runtimeRetired, !suspended, !Task.isCancelled, revision == generation else { return false }
            if case .terminal(let outcome) = result {
                guard rememberTerminalStatus(runID: offer.runID, outcome: outcome) else { return false }
                if finalizeArchivedRun(runID: offer.runID, outcome: outcome) { return true }
                reconciling = false
                await refresh(silent: true, preserveLoadedOlder: true)
                return !uncertain && !recoveryRecordsUnreadable
            }
            notice = "服务暂未确认任务结束，消息已保留。请同步状态后再处理。"
            return false
        } catch {
            guard revision == generation, !runtimeRetired, !suspended else { return false }
            if handleAuthenticationFailure(error) { return false }
            observedRun.observe(.unknown(runID: offer.runID))
            notice = "暂时无法确认恢复结果，不会自动重复提交。请同步状态。"
            return false
        }
    }

    @discardableResult
    func upsertPendingApproval(_ pending: ChatPendingApproval) -> Bool {
        if let index = pendingApprovals.firstIndex(where: { $0.id == pending.id }) {
            if pendingApprovals[index] != pending { pendingApprovals[index] = pending }
            return false
        }
        pendingApprovals.append(pending)
        return true
    }

    @discardableResult
    func upsertPendingClarify(_ pending: ChatPendingClarify) -> Bool {
        if let index = pendingClarifies.firstIndex(where: { $0.id == pending.id }) {
            if pendingClarifies[index] != pending { pendingClarifies[index] = pending }
            return false
        }
        pendingClarifies.append(pending)
        return true
    }

    func removePendingApproval(id: String) {
        guard let index = pendingApprovals.firstIndex(where: { $0.id == id }) else { return }
        let removed = pendingApprovals.remove(at: index)
        onApprovalResolved?(sessionID, removed.requestID)
        if pendingApprovals.isEmpty { approving = false }
    }

    func removePendingClarify(id: String) {
        guard let index = pendingClarifies.firstIndex(where: { $0.id == id }) else { return }
        let removed = pendingClarifies.remove(at: index)
        onClarifyResolved?(sessionID, removed.requestID)
        if pendingClarifies.isEmpty { clarifying = false }
    }

    func removePendingApprovals(for runID: String?) {
        let removed = pendingApprovals.filter { $0.runID != runID }
        guard !removed.isEmpty else { return }
        pendingApprovals.removeAll { $0.runID != runID }
        for request in removed { onApprovalResolved?(sessionID, request.requestID) }
        if pendingApprovals.isEmpty { approving = false }
    }

    func removePendingApproval(requestID: String, runID: String, generation: Int? = nil) {
        guard let pending = pendingApprovals.first(where: {
            $0.requestID == requestID && $0.runID == runID &&
            (generation == nil || $0.executionGeneration == generation)
        }) else { return }
        removePendingApproval(id: pending.id)
    }

    func removePendingClarifies(for runID: String?) {
        let removed = pendingClarifies.filter { $0.runID != runID }
        guard !removed.isEmpty else { return }
        pendingClarifies.removeAll { $0.runID != runID }
        for request in removed { onClarifyResolved?(sessionID, request.requestID) }
        if pendingClarifies.isEmpty { clarifying = false }
    }

    func restorePendingControls(_ snapshot: GatewayPendingControlSnapshot, runID: String) {
        var nextApprovals: [ChatPendingApproval] = []
        var nextClarifies: [ChatPendingClarify] = []
        var incomplete = snapshot.hasIncompleteControl
        for frame in snapshot.frames {
            switch frame.event {
            case "approval":
                guard let pending = ChatPendingApproval.make(from: frame, runID: runID),
                      pending.runID == runID, pending.requestID != nil else {
                    incomplete = true
                    continue
                }
                nextApprovals.append(pending)
            case "clarify":
                guard let pending = ChatPendingClarify.make(from: frame, runID: runID),
                      pending.runID == runID else {
                    incomplete = true
                    continue
                }
                nextClarifies.append(pending)
            default:
                incomplete = true
            }
        }

        if incomplete {
            for pending in nextApprovals { _ = upsertPendingApproval(pending) }
            for pending in nextClarifies { _ = upsertPendingClarify(pending) }
            incompletePendingControlsRunID = runID
            notice = incompletePendingControlsNotice
            return
        }

        if incompletePendingControlsRunID == runID {
            incompletePendingControlsRunID = nil
            if notice == incompletePendingControlsNotice { notice = nil }
        }
        let oldApprovals = pendingApprovals.filter { $0.runID == runID }
        let oldClarifies = pendingClarifies.filter { $0.runID == runID }
        pendingApprovals.removeAll { $0.runID == runID }
        pendingClarifies.removeAll { $0.runID == runID }
        for pending in nextApprovals { _ = upsertPendingApproval(pending) }
        for pending in nextClarifies { _ = upsertPendingClarify(pending) }

        let approvalIDs = Set(nextApprovals.map(\.id))
        let clarifyIDs = Set(nextClarifies.map(\.id))
        for request in oldApprovals where !approvalIDs.contains(request.id) {
            onApprovalResolved?(sessionID, request.requestID)
        }
        for request in oldClarifies where !clarifyIDs.contains(request.id) {
            onClarifyResolved?(sessionID, request.requestID)
        }
        if pendingApprovals.isEmpty { approving = false }
        if pendingClarifies.isEmpty { clarifying = false }
    }

    func removePendingClarify(requestID: String, runID: String? = nil, generation: Int? = nil) {
        guard let active = runID ?? streamID,
              let pending = pendingClarifies.first(where: {
                  $0.requestID == requestID && $0.runID == active &&
                  (generation == nil || $0.executionGeneration == generation)
              }) else { return }
        removePendingClarify(id: pending.id)
    }

    func canRespondToApproval(requestID: String, choice: String, expected: ChatPendingApproval? = nil) -> Bool {
        guard let pending = pendingApprovals.first(where: { $0.id == requestID }) else {
            return false
        }
        return (expected == nil || expected == pending) && !approving && !suspended &&
            !runtimeRetired && running && !stopping && !reconciling &&
            pending.requestID != nil && pending.choices.contains(choice) &&
            streamID == pending.runID && !pending.runID.isEmpty
    }

    func canRespondToClarify(requestID: String, expected: ChatPendingClarify? = nil) -> Bool {
        guard let pending = pendingClarifies.first(where: { $0.id == requestID }) else {
            return false
        }
        return (expected == nil || expected == pending) && !clarifying && !suspended &&
            !runtimeRetired && running && !stopping && !reconciling &&
            streamID == pending.runID && !pending.runID.isEmpty
    }

    func respondToApproval(_ choice: String, requestID: String? = nil, expected: ChatPendingApproval? = nil) async {
        let target: ChatPendingApproval?
        if let requestID {
            target = pendingApprovals.first { $0.id == requestID }
        } else {
            target = pendingApprovals.count == 1 ? pendingApproval : nil
        }
        guard let pending = target,
              canRespondToApproval(requestID: pending.id, choice: choice, expected: expected ?? pending) else { return }
        guard !pending.runID.isEmpty else {
            notice = "无法确定这条审批所属的轮次，请刷新会话后重试。"
            return
        }
        approving = true
        let generation = revision
        let submission = UUID()
        approvalSubmission = submission
        defer { if approvalSubmission == submission { approving = false } }
        do {
            guard let requestID = pending.requestID else { return }
            let outcome = try await api.approveNativeTurn(
                runID: pending.runID, choice: choice, requestID: requestID,
                executionGeneration: pending.executionGeneration)
            noteRunRecoveryState()
            guard generation == revision, !suspended,
                  pendingApprovals.contains(pending), !Task.isCancelled else { return }
            switch outcome {
            case nil:
                removePendingApproval(id: pending.id)
                notice = nil
                recordRuntimeLog(.info, "approval", "choice=\(choice) accepted")
            case "unsupported":
                notice = "当前服务端不支持在 App 内完成这次审批。"
                error = notice
            case "not_pending":
                removePendingApproval(id: pending.id)
                notice = "这条审批已经失效（超时或被别处处理），稍后会同步最新状态。"
            case .some:
                notice = "服务未能接受这次审批，已保留请求，可同步后重试。"
                error = notice
            }
        } catch {
            guard generation == revision, !suspended,
                  pendingApprovals.contains(pending), !Task.isCancelled else { return }
            if handleAuthenticationFailure(error) { return }
            self.error = HermesErrorPresentation.userMessage(for: error)
            recordRuntimeLog(.error, "approval",
                                             "choice=\(choice) failed category=\(Self.runtimeErrorCategory(error))")
        }
    }

    func clearApproval() {
        let removed = pendingApprovals
        pendingApprovals = []
        for request in removed { onApprovalResolved?(sessionID, request.requestID) }
        approvalSubmission = UUID()
        approving = false
    }

    func respondToClarify(_ answer: String, requestID: String? = nil, expected: ChatPendingClarify? = nil) async {
        let target: ChatPendingClarify?
        if let requestID {
            target = pendingClarifies.first { $0.id == requestID }
        } else {
            target = pendingClarifies.count == 1 ? pendingClarify : nil
        }
        guard let pending = target,
              canRespondToClarify(requestID: pending.id, expected: expected ?? pending) else { return }
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            notice = "请先填写或选择一项再提交。"
            return
        }
        guard !pending.runID.isEmpty else {
            notice = "无法确定这条提问所属的轮次，请刷新会话后重试。"
            return
        }
        clarifying = true
        let generation = revision
        let submission = UUID()
        clarifySubmission = submission
        defer { if clarifySubmission == submission { clarifying = false } }
        do {
            let outcome = try await api.clarifyNativeTurn(
                runID: pending.runID, answer: text,
                requestID: pending.requestID,
                executionGeneration: pending.executionGeneration)
            noteRunRecoveryState()
            guard generation == revision, !suspended,
                  pendingClarifies.contains(pending), !Task.isCancelled else { return }
            switch outcome {
            case nil:
                removePendingClarify(id: pending.id)
                notice = nil
                recordRuntimeLog(.info, "clarify", "answered chars=\(text.count)")
            case "unsupported":
                notice = "当前服务端不支持在 App 内回答这次请求。"
                error = notice
            case "not_pending":
                removePendingClarify(id: pending.id)
                notice = "这条提问已经失效（超时或被别处处理），稍后会同步最新状态。"
            case .some:
                notice = "服务未能接受这次回答，已保留输入，可同步后重试。"
                error = notice
            }
        } catch {
            guard generation == revision, !suspended,
                  pendingClarifies.contains(pending), !Task.isCancelled else { return }
            if handleAuthenticationFailure(error) { return }
            self.error = HermesErrorPresentation.userMessage(for: error)
            recordRuntimeLog(.error, "clarify",
                                             "answer failed category=\(Self.runtimeErrorCategory(error))")
        }
    }

    func clearClarify() {
        let removed = pendingClarifies
        pendingClarifies = []
        for request in removed { onClarifyResolved?(sessionID, request.requestID) }
        clarifySubmission = UUID()
        clarifying = false
    }

    func stop() async {
        guard let active = streamID, !stopping, !submitting else { return }
        let generation = revision
        stopAcknowledged = false
        stopRejectedStatusCode = nil
        stopStatusProbeFailures = 0
        pauseQueueForRecovery()
        streamActivity = .stopping
        do {
            try await api.stopNativeTurn(streamID: active)
            noteRunRecoveryState()
            guard generation == revision, streamID == active, !Task.isCancelled else { return }
            stopAcknowledged = true
            stopRejectedStatusCode = nil
            notice = "已请求停止，正在确认回复是否结束。"
            await verifyPendingStop()
            if stopping { scheduleStopStatusPolling() }
        } catch {
            guard generation == revision, streamID == active else { return }
            if handleAuthenticationFailure(error) { return }
            self.error = HermesErrorPresentation.userMessage(for: error)
            observedRun.observe(.unknown(runID: active))
            pauseQueueForRecovery()
            if let stopError = error as? ChatStopHTTPError,
               case .rejected(let code) = stopError {
                stopRejectedStatusCode = code
                notice = "停止请求未被接受，正在同步回复状态。新消息可以先保存。"
            } else {
                stopRejectedStatusCode = nil
                notice = "暂时无法确认是否停止，正在同步回复状态。新消息可以先保存。"
            }
            await verifyPendingStop()
            if stopping { scheduleStopStatusPolling() }
        }
    }

    func verifyPendingStop() async {
        guard stopping, let active = streamID, !stopStatusProbeInFlight else { return }
        stopStatusProbeInFlight = true
        defer { stopStatusProbeInFlight = false }
        let generation = revision
        let context = runContext(for: active, generation: generation)
        do {
            let result: ActiveRunProbe
            if let receipt = activeTurnRecovery, receipt.runID == active,
               let terminal = receipt.terminalStatus { result = .terminal(terminal) }
            else { result = try await recoveryProbe(sessionID: sessionID, runID: active) }
            guard accepts(context), stopping, !Task.isCancelled else { return }
            switch result {
            case .alive:
                stopStatusProbeFailures = 0
                if stopAcknowledged {
                    notice = "已请求停止，正在等待回复结束。新消息可以先保存。"
                } else if stopRejectedStatusCode != nil {
                    notice = "停止请求未被接受，回复仍在进行。"
                } else {
                    notice = "停止请求结果未知，回复仍在进行。"
                }
            case .unknown:
                stopStatusProbeFailures = min(stopStatusProbeFailures + 1, 64)
                if stopAcknowledged {
                    notice = "已请求停止，暂时无法确认回复是否结束。"
                } else if stopRejectedStatusCode != nil {
                    notice = "停止请求未被接受，暂时无法确认回复是否结束。"
                } else {
                    notice = "停止请求结果未知，暂时无法确认回复是否结束。"
                }
            case .unresolved:
                stopStatusProbeFailures = 0
                unavailableRunStatusID = active
                automaticRecoveryQuiet = false
                observedRun.observe(.unknown(runID: active))
                pauseQueueForRecovery()
                streamID = nil
                stopAcknowledged = false
                streamActivity = .detached
                notice = "服务暂时找不到这次任务，尚不能确认是否停止。"
                scheduleAutomaticReconciliation()
            case .terminal(let outcome):
                stopStatusProbeFailures = 0
                guard rememberTerminalStatus(runID: active, outcome: outcome) else {
                    outboxStorageHealth = .degraded(reason: "terminalEvidence")
                    pauseQueueForRecovery()
                    return
                }
                if usesProtectedRunArchive {
                    observedRun.observe(.settled(runID: active, outcome: outcome))
                    if !finalizeArchivedRun(runID: active, outcome: outcome, verifiedStop: true) {
                        notice = "回复已结束，暂时无法保存最后的消息。"
                    }
                    return
                }
                #if !canImport(SwiftUI)
                let finalHistory = try await readDeliveryEvidenceHead()
                guard accepts(context), stopping, !Task.isCancelled else { return }
                guard finalHistory.sessionID == sessionID, !finalHistory.readOnly else {
                    historyFresh = false
                    pauseQueueForRecovery()
                    notice = "任务已结束，最后的回复尚未同步，请稍后重试。"
                    return
                }
                if case .active(let replacement) = finalHistory.activeRunEvidence,
                   replacement != active, activeTurnRecovery == nil, pendingSend == nil,
                   !recoveryRecordsUnreadable, lastEventID == nil,
                   buffer.messages.allSatisfy({ $0.sourceIndex != nil && $0.delivery == .confirmed }),
                   pendingApprovals.isEmpty, pendingClarifies.isEmpty {
                    try applySnapshot(finalHistory, preserveLoadedOlder: true)
                    stopStatusPollTask?.cancel()
                    stopStatusPollTask = nil
                    stopStatusPollTicket = nil
                    stopAcknowledged = false
                    stopRejectedStatusCode = nil
                    pauseQueueForRecovery()
                    attach(streamID: replacement)
                    return
                }
                guard finalHistory.activeRunEvidence == .absent else {
                    if case .active(let other) = finalHistory.activeRunEvidence {
                        observedRun.observe(.active(runID: other))
                    } else {
                        observedRun.observe(.unknown(runID: active))
                    }
                    pauseQueueForRecovery()
                    notice = "任务已结束，最后的回复尚未同步，请稍后重试。"
                    return
                }
                stopStatusPollTask?.cancel()
                stopStatusPollTask = nil
                stopStatusPollTicket = nil
                stopAcknowledged = false
                stopRejectedStatusCode = nil
                revision &+= 1
                streamTask?.cancel()
                streamTask = nil
                streamID = nil
                clearApproval()
                clearClarify()
                if outcome == .cancelled || outcome == .interrupted {
                    buffer.appendStopNotice()
                }
                streamActivity = .detached
                if try !settleFixtureRunFromHistory(finalHistory, runID: active, outcome: outcome) {
                    scheduleAutomaticReconciliation()
                }
                #endif
            }
        } catch {
            guard accepts(context), stopping else { return }
            if handleAuthenticationFailure(error) { return }
            self.error = HermesErrorPresentation.userMessage(for: error)
            stopStatusProbeFailures = min(stopStatusProbeFailures + 1, 64)
            observedRun.observe(.unknown(runID: active))
            pauseQueueForRecovery()
            notice = "暂时无法同步停止状态或最后的回复，不会重复发送消息。"
        }
    }

    func scheduleStopStatusPolling() {
        guard stopStatusPollTask == nil, stopping, let active = streamID,
              !suspended else { return }
        let generation = revision
        let ticket = UUID()
        stopStatusPollTicket = ticket
        let delays = stopStatusPollDelaysNanoseconds
        stopStatusPollTask = RecoveryScheduler.shared.startOwner(key: recoveryOwnerKey, ticket: ticket,
            onFinish: { [weak self] in
                guard let self, self.stopStatusPollTicket == ticket else { return }
                self.stopStatusPollTask = nil
                self.stopStatusPollTicket = nil
            }) { [weak self] in
            guard let self else { return }
            var attempt = 0
            while !Task.isCancelled {
                let delay: UInt64
                if !self.recoveryPresentationVisible {
                    delay = self.stopStatusPollOffscreenNanoseconds
                } else if attempt < delays.count {
                    delay = delays[attempt]
                } else {
                    delay = self.stopStatusPollSteadyNanoseconds
                }
                let backoff = self.stopStatusProbeFailures == 0 ? 0
                    : self.automaticReconciliationDelaysNanoseconds.dropFirst(self.stopStatusProbeFailures - 1).first
                        ?? self.automaticReconciliationDelaysNanoseconds.last ?? 0
                do { try await Task.sleep(nanoseconds: max(delay, backoff)) }
                catch { return }
                guard !Task.isCancelled, generation == self.revision,
                      self.streamID == active, self.stopping, !self.suspended,
                      !self.authenticationRequired else { return }
                await self.verifyPendingStop()
                guard !Task.isCancelled, generation == self.revision,
                      self.streamID == active, self.stopping, !self.suspended else { return }
                attempt = min(attempt + 1, delays.count)
            }
        }
    }

    @discardableResult func handleAuthenticationFailure(_ error: Error) -> Bool {
        guard api.requiresAuthentication(after: error) else { return false }
        recordRuntimeLog(.error, "auth", "session expired category=\(Self.runtimeErrorCategory(error))")
        revision &+= 1
        publishTask?.cancel()
        publishTask = nil
        streamTask?.cancel()
        streamTask = nil
        stopStatusPollTask?.cancel()
        stopStatusPollTask = nil
        stopStatusPollTicket = nil
        stopAcknowledged = false
        stopRejectedStatusCode = nil
        buffer = ChatTranscript()
        confirmedHistory = nil
        confirmedHistoryEnd = nil
        settledAttachmentPaths = []
        lastEventID = nil
        streamID = nil
        olderOffset = 0
        sessionModel = nil
        sessionProvider = nil
        suspended = false
        authenticationRequired = true
        submitting = false
        historyReadActivity = .idle
        streamActivity = .detached
        readOnly = true
        observedRun.observe(.unknown(runID: activeTurnRecovery?.runID))
        pauseQueueForRecovery()
        lastFinalizedRecord = nil
        clearApproval()
        clearClarify()
        pendingAbsent = false
        self.error = HermesErrorPresentation.userMessage(for: error)
        notice = "登录状态已失效，请重新登录后读取历史。"
        flush()
        if !authenticationReported {
            authenticationReported = true
            onAuthenticationRequired?()
        }
        return true
    }

}
