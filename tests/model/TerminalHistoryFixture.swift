import Foundation

/// True only when this exact Run is being reported as still active.
///
/// A snapshot that reports no active Run, an unknown/tombstoned Run, or a
/// different Run does not contradict a terminal result for `runID`. This is the
/// distinction that previously turned an expired `/v1/runs/{id}` (404 →
/// tombstone) into a permanent send lock.
func isRunReportedActive(_ snap: ChatSnapshot, runID: String) -> Bool {
    if case .active(let activeRun) = snap.activeRunEvidence { return activeRun == runID }
    return false
}

/// One final-history evidence policy used by all transport/status owners.
/// The exact receipt cannot be replaced by another Run's evidence.
enum RunFinalizer {
    /// Whether an authoritatively terminal Run may be settled.
    ///
    /// The history snapshot is no longer required to prove the Run ended: a
    /// validated terminal status already is that proof. What history may still
    /// do is *contradict* it — if the same Run is being reported as active, the
    /// snapshot is stale and must not settle. A tombstoned (`unknown`) or
    /// expired-status snapshot never blocks, which is what previously locked a
    /// conversation forever once `/v1/runs/{id}` started returning 404.
    ///
    /// `recoveredOutput` is the Run status endpoint's own `output` (the final
    /// reply text). When history has not caught up yet, that is still reliable
    /// content evidence for a `completed` turn, so the user can keep chatting
    /// instead of waiting for a match that may never arrive.
    static func canSettle(_ pages: [ChatSnapshot], sessionID: String,
                          runID: String, receipt: ActiveTurnRecovery?,
                          outcome: RunTerminalStatus,
                          requireReply: Bool, allowAdditionalUsers: Bool = false,
                          recoveredOutput: String? = nil) -> Bool {
        guard let newest = pages.first, newest.sessionID == sessionID,
              !newest.readOnly else { return false }
        // Only this exact Run being still alive contradicts its own terminal
        // result. Another Run's evidence belongs to a different turn.
        if case .active(let activeRun) = newest.activeRunEvidence, activeRun == runID { return false }
        if let receipt, receipt.runID != runID { return false }
        if outcome != .completed { return true }
        if let receipt {
            if receipt.confirmsCompletion(in: pages,
                allowEmptyReply: !requireReply &&
                    (receipt.terminalAllowsEmptyReply == true || receipt.commandAllowsEmptyReply == true),
                allowAdditionalUsers: allowAdditionalUsers) { return true }
            // History has not matched yet; the Run's own final response is
            // already in hand, so the turn is settled and content is preserved.
            if let recoveredOutput, !recoveredOutput.isEmpty { return true }
            return false
        }
        if !requireReply { return true }
        return !(recoveredOutput?.isEmpty ?? true)
    }
}

/// Terminal completion rules for the historical combined-history fixture.
enum ChatRuntimeCoordinator {
    enum TerminalAction: Equatable {
        case verifyStop
        case keepLocked
        case finishWithoutDispatch
        case finishAndDispatch
    }

    static func terminalAction(stopPending: Bool, sameRun: Bool,
                               terminalFrame: Bool, finalHistoryConfirmed: Bool,
                               successful: Bool, uncertain: Bool, userPaused: Bool,
                               recoveryPaused: Bool) -> TerminalAction {
        if stopPending { return .verifyStop }
        guard sameRun, terminalFrame, finalHistoryConfirmed, !uncertain else {
            return .keepLocked
        }
        return !successful || userPaused || recoveryPaused
            ? .finishWithoutDispatch : .finishAndDispatch
    }
}


extension NativeChatModel {
    /// Relax only the content matching rule after exact terminal proof.
    /// If SSE text remains visible, require its exact canonical counterpart
    /// before using a multi-user proof that would replace the projection.
    private func permitsAdditionalUserTurns(_ snap: ChatSnapshot, receipt: ActiveTurnRecovery?) -> Bool {
        guard let receipt, receipt.terminalStatus == .completed,
              streamID == nil || streamID == receipt.runID else { return false }
        let streamed = buffer.messages.filter { $0.role == "assistant" && $0.id.hasPrefix("streaming:") }
        if streamed.isEmpty { return true }
        guard let boundary = receipt.historyEnd else { return false }
        var remaining = snap.messages.filter {
            $0.role == "assistant" && ($0.sourceIndex ?? -1) >= boundary && !receipt.knownIDs.contains($0.id)
        }[...]
        for row in streamed {
            guard let index = remaining.firstIndex(where: {
                $0.content == row.content && $0.attachmentPaths == row.attachmentPaths
            }) else { return false }
            remaining = remaining.dropFirst(remaining.distance(from: remaining.startIndex, to: index) + 1)
        }
        return true
    }

    func settleFixtureRunFromHistory(_ snap: ChatSnapshot, runID: String,
                             outcome: RunTerminalStatus,
                             historyWalk: RecoveryHistoryWalk? = nil,
                             restoreAutomaticQueue: Bool = false) throws -> Bool {
        guard !runtimeRetired, !suspended,
              activeTurnRecovery?.runID == runID || activeTurnRecovery == nil else { return false }
        let streamedReply = buffer.messages.contains { $0.role == "assistant" && $0.id.hasPrefix("streaming:") }
        let receipt = activeTurnRecovery
        let pages = [snap]
        let allowAdditionalUsers = permitsAdditionalUserTurns(snap, receipt: receipt)
        let walked = receipt.map { saved in
            historyWalk.map {
                $0.matchesHead(snap) && $0.provesAccepted(saved, requireReply: streamedReply,
                    allowAdditionalUsers: allowAdditionalUsers)
            } == true
        } == true
        // The Run's own final reply, persisted with its terminal status. When
        // history has not matched yet this is still content evidence, so an
        // ended turn does not keep the composer locked.
        let recoveredOutput = api.runTerminalOutput(sessionID: sessionID, runID: runID)
        let historyProven = (snap.sessionID == sessionID && walked) ||
              RunFinalizer.canSettle(pages, sessionID: sessionID, runID: runID,
                receipt: receipt, outcome: outcome, requireReply: streamedReply,
                allowAdditionalUsers: allowAdditionalUsers)
        guard historyProven ||
              (!api.carriesRunSubmissionIdentity &&
               RunFinalizer.canSettle(pages, sessionID: sessionID, runID: runID,
                receipt: receipt, outcome: outcome, requireReply: streamedReply,
                allowAdditionalUsers: allowAdditionalUsers,
                recoveredOutput: recoveredOutput)) else {
            latestRecoverySnapshot = snap
            // D：终态已是权威事实，缺的只是历史内容；不能因此写 observedRun。
            historyFresh = false
            pauseQueueForRecovery()
            notice = "任务已结束，最终回复仍在同步。"
            return false
        }
        let previousUserPause = queueUserPaused
        let previousRecoveryPause = queueRecoveryPaused
        guard saveFinalizedOutcome(runID: runID, outcome: outcome, history: snap) else {
            // C：本地终态记录写不进去。
            outboxStorageHealth = .degraded(reason: "finalized outcome not saved")
            pauseQueueForRecovery()
            return false
        }
        try applySnapshot(snap, preserveLoadedOlder: true, verifiedTerminalRunID: runID)
        guard clearAcceptedTurnRecovery() else {
            // C：删不掉本地受理凭据。
            outboxStorageHealth = .degraded(reason: "accepted receipt not cleared")
            pauseQueueForRecovery()
            return false
        }
        // 事实：终态回复的正文已经由权威历史落进投影（`applySnapshot` 成功），
        // 受理凭据也已清算。这一轮在内容上补齐了。
        // 收尾成功：Run 由服务端终态结算；剩余阻塞只来自这笔本地 POST
        // 和本地记录的可读性，历史新鲜度不在其中。
        observedRun.observe(.settled(runID: runID, outcome: outcome))
        if pendingSend == nil {
            submissionDisposition = .none
        } else {
            submissionDisposition = pendingAbsent ? .absent : .awaitingDecision
        }
        outboxStorageHealth = recoveryRecordsUnreadable
            ? .degraded(reason: "recovery records unreadable") : .ok
        if restoreAutomaticQueue && outcome == .completed && !uncertain {
            // Recovery cannot change the separately persisted user pause.
            queueUserPaused = previousUserPause
            queueRecoveryPaused = previousRecoveryPause
        } else {
            pauseQueueForRecovery()
        }
        reapedTransportRunID = nil
        acceptedHistoryWalk = nil
        if !uncertain {
            notice = outcome.notice
        }
        return !uncertain
    }

    /// Manual, bounded, read-only recovery for a long agent turn. The normal
    /// history GET is only 60 raw rows, including many invisible tool records;
    /// a valid accepted receipt may therefore precede the visible tail.
    /// Never unlock on gaps, a changed session/run, or partial evidence.
    func reconcileLongAcceptedRun() async -> Bool {
        guard let receipt = activeTurnRecovery,
              error == nil,
              let latest = latestRecoverySnapshot,
              latest.sessionID == sessionID, !latest.readOnly,
              latest.activeRunEvidence == .absent,
              !submitting, !loading, !syncing, !running, !reconciling,
              !suspended else { return false }
        // Gateway absence may describe only its local index. Neither a
        // matching user row nor visible assistant text is terminal authority.
        guard !api.carriesRunSubmissionIdentity || receipt.terminalStatus != nil else {
            probeAcceptedRun(receipt)
            return false
        }
        guard let boundary = receipt.historyEnd else {
            notice = "缺少本轮发送前的历史位置，无法仅凭历史确认结束。"
            return false
        }
        if latest.activeStreamID == receipt.runID {
            notice = "上一条回复仍在进行，新消息可以先保存。"
            return false
        }
        guard latest.activeStreamID == nil else {
            notice = "服务端仍有任务在进行，新消息可以先保存。"
            return false
        }
        guard latest.olderOffset > boundary else {
            notice = "暂时无法确认回复是否完整，请稍后同步。"
            return false
        }
        let generation = revision
        reconciling = true
        defer { reconciling = false }
        if acceptedHistoryWalk?.ownerID != receipt.runID ||
            acceptedHistoryWalk?.boundary != boundary ||
            acceptedHistoryWalk?.knownIDs != receipt.knownIDs ||
            acceptedHistoryWalk?.text != receipt.text ||
            acceptedHistoryWalk?.attachmentPaths != receipt.attachmentPaths ||
            acceptedHistoryWalk?.matchesHead(latest) != true {
            acceptedHistoryWalk = RecoveryHistoryWalk(ownerID: receipt.runID, boundary: boundary,
                knownIDs: receipt.knownIDs, text: receipt.text, attachmentPaths: receipt.attachmentPaths,
                head: latest)
        }
        guard var walk = acceptedHistoryWalk else { return false }
        // Bounded per pass, not a permanent limit on the turn.
        for _ in 0..<max(1, recoveryPagesPerPass) where !walk.complete {
            guard generation == revision, activeTurnRecovery == receipt,
                  !Task.isCancelled, !suspended else { return false }
            let cursor = walk.cursor
            do {
                let older = try await api.readHistoryPage(sessionID: sessionID, before: cursor)
                guard generation == revision, activeTurnRecovery == receipt,
                      !Task.isCancelled, !suspended else { return false }
                guard older.sessionID == sessionID, !older.readOnly,
                      older.rawMessageEndIndex == cursor,
                      older.olderOffset < cursor,
                      (api.separatesRunAndHistory || older.activeRunEvidence == .absent) else {
                    acceptedHistoryWalk = nil
                    notice = "暂时无法读取完整消息，请稍后同步。"
                    return false
                }
                // Content pages cannot grant or revoke execution authority.
                // Combined historical fixtures must still report no active Run.
                if !api.separatesRunAndHistory && older.activeStreamID != nil {
                    acceptedHistoryWalk = nil
                    return false
                }
                guard (api.separatesRunAndHistory ? walk.appendContentPage(older) : walk.append(older)) else { acceptedHistoryWalk = nil; return false }
                acceptedHistoryWalk = walk
            } catch {
                guard generation == revision, !Task.isCancelled else { return false }
                if handleAuthenticationFailure(error) { return false }
                if HistoryLoadFailure.classify(error) != .transient { acceptedHistoryWalk = nil }
                self.error = error.localizedDescription
                notice = "较早的消息同步失败，未重复发送。"
                return false
            }
        }
        guard walk.complete else {
            notice = "正在同步较长的回复，进度已保留。"
            recordRuntimeLog(.info, "recovery", "history walk retained progress")
            return false
        }
        guard walk.provesAccepted(receipt, requireReply: true,
            allowAdditionalUsers: permitsAdditionalUserTurns(latest, receipt: receipt)) else {
            notice = "暂时无法确认上一条消息是否送达，新消息可以先保存。"
            return false
        }
        // Re-check the live tail after pagination: another client may have
        // appended rows or restarted execution while we were reading pages.
        do {
            let current = try await readDeliveryEvidenceHead()
            guard generation == revision, activeTurnRecovery == receipt,
                  !Task.isCancelled, !suspended else { return false }
            guard current.sessionID == sessionID, current.activeRunEvidence == .absent,
                  !current.readOnly,
                  walk.matchesHead(current) else {
                acceptedHistoryWalk = nil
                notice = "同步期间消息或回复状态发生变化，请重新同步。"
                return false
            }
            let finalized = try settleFixtureRunFromHistory(current, runID: receipt.runID,
                outcome: receipt.terminalStatus ?? .completed,
                historyWalk: walk)
            if finalized {
                error = nil
                self.recordRuntimeLog(.info, "recovery",
                    "long-run history verified to boundary without POST")
            }
            return finalized
        } catch {
            guard generation == revision, !Task.isCancelled else { return false }
            if handleAuthenticationFailure(error) { return false }
            self.error = error.localizedDescription
            notice = "暂时无法确认回复是否结束，请稍后同步。"
            return false
        }
    }

    func settleFixtureStreamTerminal(runID active: String, generation: UInt,
                                     outcome: RunTerminalStatus, failure terminalFailure: String?) async {
        // 只有「干净收尾」才允许放行排队的那条：中断、核对失败、
        // 结果不确定都必须把队列留着，让用户看见它还没发出去。
        var settled = false
        var finalHistoryConfirmed = false
        do {
            // Terminal SSE is not proof that the server's final
            // assistant history row has been committed. GET only:
            // never replay the accepted POST or clear its receipt.
            let streamedAssistantPresent = buffer.messages.contains {
                $0.role == "assistant" && $0.id.hasPrefix("streaming:")
            }
            let receipt = activeTurnRecovery
            var snap = try await readDeliveryEvidenceHead()
            let recoveredOutput = api.runTerminalOutput(sessionID: sessionID, runID: active)
            for attempt in 0..<3 {
                guard accepts(runContext(for: active, generation: generation)),
                      !Task.isCancelled else { return }
                if RunFinalizer.canSettle([snap], sessionID: sessionID,
                    runID: active, receipt: receipt, outcome: outcome,
                    requireReply: streamedAssistantPresent,
                    recoveredOutput: recoveredOutput) { break }
                if attempt == 2 {
                    // Only this Run being reported alive contradicts
                    // its own terminal result; a missing or
                    // tombstoned status does not.
                    if snap.sessionID == sessionID, !snap.readOnly,
                       !isRunReportedActive(snap, runID: active) {
                        latestRecoverySnapshot = snap
                    }
                    // D：回复已在屏上，纯历史没落盘。
                    historyFresh = false
                    pauseQueueForRecovery()
                    streamActivity = .detached
                    reconciling = false
                    notice = "回复已结束，最后的消息尚未同步；已保留内容并暂停队列。"
                    flush()
                    self.recordRuntimeLog(.warning, "stream",
                        "final history pending run=\(active) attempts=3")
                    return
                }
                try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 200_000_000)
                snap = try await readDeliveryEvidenceHead()
            }
            guard accepts(runContext(for: active, generation: generation)),
                  !Task.isCancelled else { return }
            let finalized = try settleFixtureRunFromHistory(snap, runID: active,
                outcome: outcome, restoreAutomaticQueue: true)
            error = terminalFailure
            if finalized && outcome == .completed { completedReplies &+= 1 }
            reconciling = false
            streamActivity = .detached
            finalHistoryConfirmed = finalized
            settled = finalized && outcome == .completed
        } catch {
            guard generation == revision, !Task.isCancelled else { return }
            if handleAuthenticationFailure(error) { return }
            self.error = error.localizedDescription
            // 核对失败：本轮结局仍无证据，退回静止态。
            // D：只说明这次历史没读到，不据此改判 Run 的死活。
            streamActivity = .detached
            // D：收尾的那次历史 GET 失败。
            historyFresh = false
            notice = "消息同步失败，已保留本地内容，请稍后重试。"
        }
        let decision = ChatRuntimeCoordinator.terminalAction(
            stopPending: stopping || stopAcknowledged,
            sameRun: activeTurnRecovery == nil,
            terminalFrame: true,
            finalHistoryConfirmed: finalHistoryConfirmed && self.streamID == nil,
            successful: settled, uncertain: uncertain,
            userPaused: queueUserPaused, recoveryPaused: queueRecoveryPaused)
        if decision == .keepLocked {
            // An unmatched receipt or inconclusive final history
            // cannot be made safe merely by reaching idle.
            //
            // 这里是策略汇点：把 `.keepLocked` 还原成它真正持有的事实，
            // 否则历史没证完也会长出一把 Run 锁。
            if activeTurnRecovery != nil {
                // 已受理但本地凭据未清算。
                submissionDisposition = .acceptedUnretired
            } else {
                historyFresh = false
            }
            pauseQueueForRecovery()
            notice = notice ?? "尚无法确认回复是否结束，请同步状态。"
        }
        if decision == .finishAndDispatch {
            // 斜杠命令的兜底说明：命令已原样转发，但服务端没有任何
            // 可见回应（既没报错也没产出正文）。这时必须讲清「客户端
            // 只能转发、语义由服务端决定」，否则用户会以为命令静默失败。
            if let command = pendingSlashCommand {
                let hasAssistantOutput = buffer.messages.contains { $0.role != "user" }
                if !hasAssistantOutput {
                    notice = ChatSlashCommand.noEffectNotice(for: command)
                }
            }
            pendingSlashCommand = nil
            await flushQueuedIfNeeded(completedStreamID: active)
        }
    }
}
