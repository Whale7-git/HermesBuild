import Foundation

private enum RunStatusLockdown {
    case run(GatewayRunObservation)
    case storeDegraded(reason: String)
    #if !canImport(SwiftUI)
    case historyPending
    #endif
}

extension NativeChatModel {

    func warmupCachedHistory() async {
        guard !historyReadAttempted, !Task.isCancelled else { return }
        historyReadAttempted = true
        let generation = revision
        let cached = await historyStore?.load()
        guard generation == revision, !Task.isCancelled else { return }
        guard let cached, cached.sessionID == sessionID,
              buffer.messages.isEmpty, buffer.tools.isEmpty else { return }
        buffer = ChatTranscript()
        buffer.messages = Array(cached.messages.suffix(Self.cachedWarmupMessages))
        let visibleIDs = Set(buffer.messages.map(\.id))
        buffer.tools = Array(cached.tools.filter {
            $0.afterMessageID.map { visibleIDs.contains($0) } ?? true
        }.suffix(Self.cachedWarmupMessages))
        buffer.usage = cached.usage
        if cached.uncachedToolCount > 0 && notice == nil {
            notice = "本地尚缺 \(cached.uncachedToolCount) 项工具记录，联网后可同步。"
        }
        olderOffset = max(cached.olderOffset, buffer.messages.first?.sourceIndex ?? cached.olderOffset)
        sessionModel = cached.model
        streamID = nil
        lastEventID = nil
        historyReadActivity = .cached(savedAt: cached.savedAt, syncing: loading || syncing)
        flush()
    }

    private func settleAcceptedRunFromHistory(
        head: ChatSnapshot,
        receipt: ActiveTurnRecovery,
        generation: UInt,
        preserveLoadedOlder: Bool
    ) async throws -> Bool {
        guard api.separatesRunAndHistory,
              generation == revision, !Task.isCancelled,
              !runtimeRetired, !suspended, !submitting, !stopping, !running,
              activeTurnRecovery == receipt, receipt.terminalStatus == nil,
              head.sessionID == sessionID, !head.readOnly,
              pendingApprovals.isEmpty, pendingClarifies.isEmpty,
              let historyEnd = receipt.historyEnd else { return false }
        let requiresFreshMissingRunProof: Bool
        switch head.activeRunEvidence {
        case .absent:
            requiresFreshMissingRunProof = false
        case .unknown:
            guard head.unavailableRunID == receipt.runID,
                  api.canSettleHistoryContent(sessionID: sessionID, runID: receipt.runID) else {
                return false
            }
            requiresFreshMissingRunProof = true
        case .active:
            return false
        }

        let covered: ChatSnapshot
        if head.olderOffset <= historyEnd {
            covered = head
        } else {
            var progress = HistorySyncCoordinator.Progress()
            covered = try await HistorySyncCoordinator.cover(head: head,
                earliest: historyEnd, progress: &progress, maxPages: 128) { id, before in
                    try await api.readHistoryPage(sessionID: id, before: before)
                }
        }
        guard generation == revision, !Task.isCancelled, !runtimeRetired, !suspended,
              activeTurnRecovery == receipt,
              let proof = receipt.historyContentSettlement(in: [covered]) else { return false }

        let currentHead = try await api.readHistoryPage(sessionID: sessionID, before: nil)
        guard generation == revision, !Task.isCancelled, !runtimeRetired, !suspended,
              activeTurnRecovery == receipt,
              currentHead.sessionID == head.sessionID, !currentHead.readOnly,
              currentHead.olderOffset == head.olderOffset,
              currentHead.rawMessageEndIndex == head.rawMessageEndIndex,
              currentHead.messages == head.messages, currentHead.tools == head.tools else {
            return false
        }

        let canonicalReplies = covered.messages.filter {
            $0.role == "assistant" && ($0.sourceIndex ?? -1) >= historyEnd
        }
        let streamed = buffer.messages.filter { $0.id.hasPrefix("streaming:") }
        guard (streamed.allSatisfy { local in
            canonicalReplies.contains {
                $0.content.hasPrefix(local.content) &&
                    $0.attachmentPaths == local.attachmentPaths
            }
        }) else { return false }

        if requiresFreshMissingRunProof {
            guard try await api.confirmsMissingRunForHistorySettlement(
                      sessionID: sessionID, runID: receipt.runID),
                  generation == revision, !Task.isCancelled,
                  activeTurnRecovery == receipt else { return false }
        }
        guard finalizeArchivedRun(runID: receipt.runID, outcome: nil,
                historySettlement: (pages: [covered], proof: proof)) else {
            return false
        }
        let (earlierMessages, earlierTools) = applyHistoryContent(
            covered, preserveLoadedOlder: preserveLoadedOlder)
        confirmedHistoryEnd = proof.coveredTo
        bindPlaceholderCandidates(in: covered)
        var record = ChatHistoryRecord(snapshot: covered)
        if !earlierMessages.isEmpty {
            record.messages.insert(contentsOf: earlierMessages, at: 0)
            record.tools.insert(contentsOf: earlierTools, at: 0)
            record.olderOffset = olderOffset
        }
        confirmedHistory = record
        historyStore?.schedule(record)
        retireSynchronizedArchives(in: covered)
        historyFresh = true
        historyLoadFailurePending = false
        authenticationReported = false
        error = nil
        clearRecoveryPauseAfterQueueProof()
        requestOutboxDispatch()
        flush()
        return true
    }

    func load(silent: Bool = false, preserveLoadedOlder: Bool = false,
              allowWhileReconciling: Bool = false) async {
        guard !runtimeRetired else { return }
        if stopping {
            suspended = false
            await verifyPendingStop()
            if stopping { scheduleStopStatusPolling() }
            return
        }
        if submitting { resumeRequested = true; return }
        guard !syncing, !loading, historyContentReadGeneration != revision else { return }
        guard allowWhileReconciling || !reconciling else { return }
        if running && streamTask != nil { return }
        restoreUnreadableRecoveryRecords()
        restoreKeyedQueuedPendingIfNeeded()
        latestRecoverySnapshot = nil
        publishTask?.cancel()
        publishTask = nil
        activeRunProbeTask?.cancel()
        activeRunProbeTask = nil
        activeRunProbeRunID = nil
        activeRunProbeTicket = nil
        revision &+= 1
        let generation = revision
        conversationStore.executionAuthorityVerified = false
        suspended = false
        restoreHistorySettledReceipt()
        streamActivity = .detached
        authenticationRequired = false
        if let savedAt = cachedHistoryDate {
            historyReadActivity = .cached(savedAt: savedAt, syncing: true)
        } else {
            historyReadActivity = silent ? .refresh : .initial
        }
        error = nil
        defer {
            if historyContentReadGeneration == generation {
                historyContentReadGeneration = nil
            }
            if generation == revision, !running {
                if let savedAt = cachedHistoryDate {
                    historyReadActivity = .cached(savedAt: savedAt, syncing: false)
                } else {
                    historyReadActivity = .idle
                }
                if needsAutomaticReconciliation {
                    scheduleAutomaticReconciliation()
                }
                scheduleArchiveBackfill()
                requestOutboxDispatch()
            }
        }
        await warmupCachedHistory()
        guard generation == revision, !Task.isCancelled else { return }
        var independentRunEvidence: SessionRunEvidence?
        var serverHistoryActiveRunID: String?
        do {
            let snap: ChatSnapshot
            if api.separatesRunAndHistory {
                if usesProtectedRunArchive, activeTurnRecovery == nil, pendingSend == nil,
                   case .settled(let runID, let outcome) = observedRun, streamID == runID {
                    guard finalizeArchivedRun(runID: runID, outcome: outcome) else {
                        notice = "回复已结束，暂时无法保存最后的消息。"
                        return
                    }
                }
                let run = try await recoveryRunEvidence()
                guard generation == revision, !Task.isCancelled, !suspended,
                      run.sessionID == sessionID else { return }
                conversationStore.executionAuthorityVerified = true
                independentRunEvidence = run
                switch run.evidence {
                case .active(let id):
                    awaitingObservedSuccessorOf = nil
                    if activeTurnRecovery == nil || activeTurnRecovery?.runID == id {
                        observedRun.observe(.active(runID: id))
                    }
                case .unknown:
                    observedRun.observe(.unknown(runID: run.unavailableRunID ?? activeTurnRecovery?.runID))
                    if let unavailable = run.unavailableRunID {
                        unavailableRunStatusID = unavailable
                        automaticRecoveryQuiet = false
                    }
                case .absent:
                    break
                }
                let status: String
                switch run.evidence {
                case .absent: status = run.serverStatus ?? "no-locally-indexed-run"
                case .active: status = run.serverStatus ?? "active"
                case .unknown: status = run.serverStatus ?? "unverified"
                }
                recordRuntimeLog(.info, "run-status", "observation=\(status)")
                if run.evidence == .absent {
                    settleObservedAbsentRun()
                }
                if let receipt = activeTurnRecovery, run.evidence == .absent,
                   api.wasMissingRunReleased(sessionID: sessionID, runID: receipt.runID),
                   finalizeArchivedRun(runID: receipt.runID, outcome: receipt.terminalStatus,
                       userConfirmedEnded: true), !readOnly { return }
                if let receipt = activeTurnRecovery,
                   run.evidence == .absent ||
                       (run.evidence == .unknown && receipt.terminalStatus != nil) {
                    let proof: ActiveRunProbe
                    if let outcome = receipt.terminalStatus { proof = .terminal(outcome) }
                    else { proof = try await recoveryProbe(sessionID: sessionID, runID: receipt.runID) }
                    guard generation == revision, !Task.isCancelled, !suspended,
                          activeTurnRecovery == receipt else { return }
                    if case .terminal(let outcome) = proof,
                       rememberTerminalStatus(runID: receipt.runID, outcome: outcome),
                       finalizeArchivedRun(runID: receipt.runID, outcome: outcome) {
                        if !readOnly { return }
                    }
                }
                if run.evidence == .absent,
                   !readOnly, !(observedRun.isActive || unresolvedExecutionOrDelivery), !recoveryRecordsUnreadable,
                   activeTurnRecovery == nil, pendingSend == nil, !reconciling,
                   !sendingWhileRunning, streamID == nil {
                    historyContentReadGeneration = generation
                    confirmedHistoryEnd = nil
                    historyFresh = false
                    finishIdleHistoryRead()
                    // A queued user turn is already durable and must not wait
                    // behind an unrelated history-content read. The Gateway
                    // Run lookup above established that this session has no
                    // unresolved execution, so dispatch the unique Outbox
                    // admission first.
                    if let first = queuedTurns.first,
                       first.isUnsubmittedAdmission,
                       queuedTurns.count == 1 {
                        requestOutboxDispatch()
                        return
                    }
                    requestOutboxDispatch()
                    await syncIdleHistoryPage(generation: generation,
                                              preserveLoadedOlder: preserveLoadedOlder)
                    if generation == revision, !running {
                        finishIdleHistoryRead()
                        requestOutboxDispatch()
                    }
                    return
                }
                let page = try await api.readHistoryPage(sessionID: sessionID, before: nil)
                guard generation == revision, !Task.isCancelled, !suspended else { return }
                if let serverActive = page.activeStreamID {
                    serverHistoryActiveRunID = serverActive
                    conversationStore.executionAuthorityVerified = true
                    observedRun.observe(.active(runID: serverActive))
                }
                snap = try ChatSnapshot(page: page, run: run)
            } else {
                snap = try await readDeliveryEvidenceHead()
            }
            guard generation == revision, !Task.isCancelled, !suspended,
                  snap.sessionID == sessionID else { return }
            if api.separatesRunAndHistory,
               snap.activeRunEvidence == .unknown || snap.activeRunEvidence == .absent,
               let receipt = activeTurnRecovery, receipt.terminalStatus == nil,
               receipt.historyEnd != nil {
                do {
                    if try await settleAcceptedRunFromHistory(head: snap, receipt: receipt,
                        generation: generation, preserveLoadedOlder: preserveLoadedOlder) {
                        return
                    }
                } catch {
                    if handleAuthenticationFailure(error) { return }
                    historyFresh = false
                }
            }
            if !api.separatesRunAndHistory {
                conversationStore.executionAuthorityVerified = true
            }
            self.recordRuntimeLog(.info, "history",
                "load ok messages=\(snap.messages.count) tools=\(snap.tools.count) active=\(snap.activeStreamID != nil)")
            try applySnapshot(snap, preserveLoadedOlder: preserveLoadedOlder)
            restoreRecoveryCheckpoint(from: snap)
            historyLoadFailurePending = false
            if pendingSend == nil && !uncertain {
                notice = lastFinalizedOutcome == .completed ? nil : lastFinalizedOutcome?.notice
            }
            if case .active(let active) = snap.activeRunEvidence {
                if api.separatesRunAndHistory, let receipt = activeTurnRecovery,
                   receipt.runID != active { return }
                if reapedTransportRunID == active ||
                    (activeTurnRecovery?.runID == active && activeTurnRecovery?.terminalStatus != nil) {
                    observedRun.observe(.active(runID: active))
                    pauseQueueForRunRecovery()
                    await settleReapedRunTransport(active: active, generation: generation)
                } else {
                    if streamID == active && streamTask != nil {
                        let connected = streamActivity == .streaming(connected: true)
                        streamActivity = .streaming(connected: connected)
                    } else {
                        attach(streamID: active)
                    }
                }
            } else if snap.activeRunEvidence == .absent && activeTurnRecovery == nil && !uncertain {
                reapedTransportRunID = nil
            }
        } catch {
            if generation == revision {
                if handleAuthenticationFailure(error) { return }
                let failure = HistoryLoadFailure.classify(error)
                self.recordRuntimeLog(failure == .transient ? .info : .error,
                    "history", "load fail kind=\(failure) category=\(Self.runtimeErrorCategory(error))")
                if failure == .transient {
                    self.error = HermesErrorPresentation.userMessage(for: error)
                    preserveExecutionOnHistoryFailure(independentRunEvidence,
                                                      historyActiveRunID: serverHistoryActiveRunID)
                    if let savedAt = cachedHistoryDate {
                        historyReadActivity = .cached(savedAt: savedAt, syncing: false)
                    } else {
                        historyReadActivity = .idle
                    }
                    notice = pendingSend != nil
                        ? "上一条消息尚未确认送达，新消息会先保存在本机。"
                        : "网络暂时不可用，正在自动重试。"
                    historyLoadFailurePending = true
                    scheduleAutomaticReconciliation()
                } else {
                    historyLoadFailurePending = false
                    self.error = HermesErrorPresentation.userMessage(for: error)
                    preserveExecutionOnHistoryFailure(independentRunEvidence,
                                                      historyActiveRunID: serverHistoryActiveRunID)
                    if let savedAt = cachedHistoryDate {
                        historyReadActivity = .cached(savedAt: savedAt, syncing: false)
                        notice = "暂未更新历史，仍可撰写消息。"
                    } else {
                        historyReadActivity = .idle
                    }
                }
            }
        }
    }

    private func preserveExecutionOnHistoryFailure(_ evidence: SessionRunEvidence?,
                                                   historyActiveRunID: String?) {
        historyFresh = false
        if let historyActiveRunID {
            conversationStore.executionAuthorityVerified = true
            observedRun.observe(.active(runID: historyActiveRunID))
        }
        guard let evidence else { return }
        switch evidence.evidence {
        case .active(let id):
            if activeTurnRecovery == nil || activeTurnRecovery?.runID == id {
                observedRun.observe(.active(runID: id))
            } else {
                observedRun.observe(.unknown(runID: activeTurnRecovery?.runID))
            }
            return
        case .unknown:
            observedRun.observe(.unknown(runID: evidence.unavailableRunID ?? activeTurnRecovery?.runID))
            return
        case .absent:
            break
        }
    }

    func loadOlder() async {
        guard canLoadOlderHistory else { return }
        let generation = revision
        let requestedOffset = olderOffset
        loadingOlder = true
        defer { loadingOlder = false }
        do {
            let snap = try await api.readHistoryPage(sessionID: sessionID, before: requestedOffset)
            guard generation == revision, olderOffset == requestedOffset,
                  !Task.isCancelled, !suspended else { return }
            guard snap.sessionID == sessionID else { throw ChatCoreError.malformed("history session mismatch") }
            guard snap.rawMessageEndIndex == requestedOffset,
                  snap.olderOffset < requestedOffset else { return }
            if uncertain {
                guard unavailableRunStatusID != nil, canDisplayUnverifiedHistory else { return }
            }
            let oldMessageIDs = Set(buffer.messages.map(\.id))
            let newMessages = snap.messages.filter { !oldMessageIDs.contains($0.id) }
            let oldToolIDs = Set(buffer.tools.map(\.id))
            let newTools = snap.tools.filter { !oldToolIDs.contains($0.id) }
            let addedBytes = newMessages.reduce(0) { $0 + Self.cost($1) }
                + newTools.reduce(0) { $0 + Self.cost($1) }
            let projectedCount = buffer.messages.count + newMessages.count
            let projectedBytes = loadedBytes + addedBytes
            guard projectedCount <= Self.maxLoadedMessages, projectedBytes <= Self.maxLoadedBytes else {
                self.recordRuntimeLog(.warning, "paging",
                    "refused page count=\(projectedCount) bytes=\(projectedBytes)")
                olderLimitReached = true
                notice = "已到本地历史窗口上限（\(Self.maxLoadedMessages) 条 / \(Self.maxLoadedBytes / 1024 / 1024) MB）。更早内容可用「导出 Markdown → 获取完整历史」查看。"
                return
            }
            buffer.messages.insert(contentsOf: newMessages, at: 0)
            buffer.tools.insert(contentsOf: newTools, at: 0)
            olderOffset = snap.olderOffset
            olderLimitReached = false
            self.recordRuntimeLog(.info, "paging",
                "page ok added=\(newMessages.count) offset=\(snap.olderOffset)")
            if !uncertain {
                confirmedHistory?.prepend(snap)
                if let confirmedHistory { historyStore?.schedule(confirmedHistory) }
            }
            flush()
        } catch {
            guard generation == revision, !Task.isCancelled, !suspended else { return }
            if error is CancellationError { return }
            if handleAuthenticationFailure(error) { return }
            self.error = HermesErrorPresentation.userMessage(for: error)
            self.recordRuntimeLog(.error, "paging", "page fail category=\(Self.runtimeErrorCategory(error))")
        }
    }

    private var loadedBytes: Int {
        buffer.messages.reduce(0) { $0 + Self.cost($1) } + buffer.tools.reduce(0) { $0 + Self.cost($1) }
    }

    private static func cost(_ message: ChatMessage) -> Int {
        160 + message.id.utf8.count + message.content.utf8.count
            + message.attachmentPaths.reduce(0) { $0 + $1.utf8.count }
    }

    private static func cost(_ tool: ChatTool) -> Int {
        160 + tool.id.utf8.count + tool.name.utf8.count + tool.args.utf8.count
            + tool.result.utf8.count + (tool.afterMessageID?.utf8.count ?? 0)
    }

    @discardableResult
    private func trimLoadedMessages() -> Bool {
        let count = buffer.messages.count
        var remainingBytes = loadedBytes
        guard count > Self.maxLoadedMessages || remainingBytes > Self.maxLoadedBytes else { return false }

        var toolBytesByAnchor: [String: Int] = [:]
        for tool in buffer.tools {
            if let anchor = tool.afterMessageID {
                toolBytesByAnchor[anchor, default: 0] += Self.cost(tool)
            }
        }
        var removedMessages = 0
        while count - removedMessages > 1 &&
              (count - removedMessages > Self.maxLoadedMessages ||
               remainingBytes > Self.maxLoadedBytes) {
            let oldest = buffer.messages[removedMessages]
            remainingBytes -= Self.cost(oldest) + (toolBytesByAnchor[oldest.id] ?? 0)
            removedMessages += 1
        }
        if removedMessages > 0 {
            buffer.messages.removeFirst(removedMessages)
            pruneOrphanedTools()
        }

        var removedTools = 0
        remainingBytes = loadedBytes
        if remainingBytes > Self.maxLoadedBytes && buffer.tools.count > 1 {
            for tool in buffer.tools.dropLast() where remainingBytes > Self.maxLoadedBytes {
                remainingBytes -= Self.cost(tool)
                removedTools += 1
            }
            if removedTools > 0 { buffer.tools.removeFirst(removedTools) }
        }
        return removedMessages > 0 || removedTools > 0
    }

    private func pruneOrphanedTools() {
        guard !buffer.tools.isEmpty else { return }
        let visible = Set(buffer.messages.map(\.id))
        let kept = buffer.tools.filter { tool in
            guard let anchor = tool.afterMessageID else { return true }
            return visible.contains(anchor)
        }
        if kept.count != buffer.tools.count { buffer.tools = kept }
    }

    private func historyPrefix(for snap: ChatSnapshot, source: ChatTranscript, preserve: Bool)
        -> (messages: [ChatMessage], tools: [ChatTool]) {
        ConversationStore.historyPrefix(for: snap, source: source, preserve: preserve,
                                        confirmedHistoryEnd: confirmedHistoryEnd, isCached: cachedHistoryDate != nil)
    }

    private func bindPlaceholderCandidates(in snap: ChatSnapshot) {
        guard !placeholderCandidates.isEmpty else { return }
        var remaining: [PlaceholderCandidate] = []
        for candidate in placeholderCandidates {
            guard let historyEnd = candidate.historyEnd,
                  snap.olderOffset <= historyEnd,
                  snap.rawMessageEndIndex >= historyEnd else {
                remaining.append(candidate)
                continue
            }
            let matches = snap.messages.filter { message in
                message.role == "user"
                    && (message.sourceIndex ?? -1) >= historyEnd
                    && !candidate.knownIDs.contains(message.id)
                    && message.content == candidate.text
                    && candidate.attachmentPaths.isSubset(of: Set(message.attachmentPaths))
            }
            guard matches.count == 1, let hit = matches.first else {
                if matches.isEmpty { remaining.append(candidate) }
                else {
                    ChatAttachmentPlaceholderStore.shared.forgetLocal(
                        scope: displayScope, sessionID: sessionID, id: candidate.localID)
                }
                continue
            }
            ChatAttachmentPlaceholderStore.shared.bind(
                scope: displayScope, sessionID: sessionID,
                localID: candidate.localID, confirmedID: hit.id)
        }
        placeholderCandidates = remaining
    }

    var usesProtectedRunArchive: Bool {
        api.carriesRunSubmissionIdentity && draftStore != nil
    }

    @discardableResult
    func finalizeArchivedRun(runID: String, outcome: RunTerminalStatus?,
                             output: String? = nil,
                             verifiedStop: Bool = false,
                             restoreAutomaticQueue: Bool = false,
                             userConfirmedEnded: Bool = false,
                             historySettlement: (pages: [ChatSnapshot],
                                                 proof: HistoryContentSettlement)? = nil) -> Bool {
        guard usesProtectedRunArchive, !runtimeRetired, !suspended, !submitting, stopping == verifiedStop,
              !authenticationRequired, !sendingWhileRunning, !recoveryRecordsUnreadable,
              streamID == nil || streamID == runID else { return false }
        let receipt = activeTurnRecovery
        if let receipt {
            guard receipt.runID == runID, receipt.terminalStatus == outcome else { return false }
        } else {
            guard let outcome, pendingSend == nil, streamID == runID,
                  observedRun == .settled(runID: runID, outcome: outcome) else { return false }
        }
        guard outcome != nil || (userConfirmedEnded &&
            api.wasMissingRunReleased(sessionID: sessionID, runID: runID)) ||
                historySettlement != nil else { return false }
        if let pending = pendingSend {
            if let receipt, pending.id == receipt.pendingSendID {
                guard pending.submissionKey == receipt.submissionKey else { return false }
            } else if historySettlement == nil {
                return false
            }
        }
        let archived: Bool
        if let receipt, let historySettlement {
            archived = archiveHistorySettledRun(receipt,
                pages: historySettlement.pages, proof: historySettlement.proof)
        } else if let receipt {
            archived = archiveTerminalRun(receipt, output: output, userConfirmedEnded: userConfirmedEnded)
        } else if let outcome {
            archived = archiveObservedTerminalRun(runID: runID, outcome: outcome, output: output)
        } else { archived = false }
        guard archived else {
            outboxStorageHealth = .degraded(reason: "run archive not saved")
            pauseQueueForRecovery()
            return false
        }
        if let receipt, let historySettlement,
           !api.settleHistoryContent(sessionID: sessionID, runID: receipt.runID,
                                     proof: historySettlement.proof) {
            outboxStorageHealth = .degraded(reason: "history settlement not saved")
            pauseQueueForRecovery()
            return false
        }
        guard clearAcceptedTurnRecovery() else { return false }
        api.retireTerminalOutput(sessionID: sessionID, runID: runID)
        if verifiedStop {
            stopStatusPollTask?.cancel()
            stopStatusPollTask = nil
            stopStatusPollTicket = nil
            stopAcknowledged = false
            stopRejectedStatusCode = nil
            revision &+= 1
            streamTask?.cancel()
            streamTask = nil
            if outcome == .cancelled || outcome == .interrupted { buffer.appendStopNotice() }
        }
        conversationStore.detachArchivedProjection(runID: runID)
        lastEventID = nil
        streamID = nil
        buffer.lastEventID = nil
        buffer.terminal = true
        unavailableRunStatusID = nil
        reapedTransportRunID = nil
        clearApproval()
        clearClarify()
        if let historySettlement {
            confirmedHistoryEnd = historySettlement.proof.coveredTo
        } else {
            confirmedHistoryEnd = nil
        }
        latestRecoverySnapshot = nil
        if let outcome { observedRun.observe(.settled(runID: runID, outcome: outcome)) }
        else { observedRun = .none }
        submissionDisposition = pendingSend == nil ? .none : .acceptedUnretired
        outboxStorageHealth = recoveryRecordsUnreadable ? .degraded(reason: "recovery records unreadable") : .ok
        historyFresh = false
        reconciling = false
        historyReadActivity = .idle
        streamActivity = .detached
        if historySettlement == nil && (!restoreAutomaticQueue || outcome != .completed || uncertain) {
            pauseQueueForRecovery()
        }
        historyLoadFailurePending = false
        if outcome == .completed || userConfirmedEnded || historySettlement != nil { error = nil }
        notice = historySettlement != nil
            ? "已在服务端历史中确认这轮回复，旧消息未重发。"
            : (userConfirmedEnded ? "已按你的确认恢复会话，旧消息未重发。"
                : (outcome == .completed ? nil : outcome?.notice))
        flush()
        scheduleArchiveBackfill()
        if receipt == nil {
            awaitingObservedSuccessorOf = runID
            observedRun = .unknown(runID: nil)
            pauseQueueForRunRecovery()
            scheduleAutomaticReconciliation(immediate: true)
        } else if historySettlement != nil {
            requestOutboxDispatch()
        } else if queuedTurns.first?.delivery == .accepted ||
            (outcome == .completed && !verifiedStop && !userConfirmedEnded) {
            requestOutboxDispatch()
        }
        recordRuntimeLog(.info, "run-settlement", "outcome=\(outcome?.rawValue ?? "user-confirmed") run=\(observedRun.label) pending=\(submissionDisposition.label) store=\(outboxStorageHealth.label) historyFresh=\(historyFresh)")
        return receipt == nil || !uncertain
    }

    private func restoreHistorySettledReceipt() {
        guard let receipt = activeTurnRecovery, receipt.terminalStatus == nil,
              let archived = archivedRunReplies.first(where: { $0.runID == receipt.runID }),
              let proof = archived.historySettlement, archived.receipt == receipt,
              api.restoreHistorySettlement(proof, sessionID: sessionID, runID: receipt.runID),
              clearAcceptedTurnRecovery() else { return }
        streamID = nil
        lastEventID = nil
        buffer.lastEventID = nil
        buffer.terminal = true
        unavailableRunStatusID = nil
        reapedTransportRunID = nil
        observedRun = .none
        submissionDisposition = pendingSend == nil ? .none : .acceptedUnretired
        confirmedHistoryEnd = nil
        latestRecoverySnapshot = nil
        outboxStorageHealth = recoveryRecordsUnreadable ? .degraded(reason: "recovery records unreadable") : .ok
        historyFresh = false
        clearRecoveryPauseAfterQueueProof()
        historyLoadFailurePending = false
        error = nil
        notice = "已在服务端历史中确认这轮回复，旧消息未重发。"
        flush()
    }

    @discardableResult
    private func displayUnverifiedHistory(_ snap: ChatSnapshot) -> Bool {
        guard canDisplayUnverifiedHistory else { return false }
        let existing = buffer.messages
        let oldTail = existing.last?.sourceIndex
        if let oldTail {
            guard snap.rawMessageEndIndex > oldTail else { return false }
            let oldByIndex = Dictionary(existing.compactMap { message in
                message.sourceIndex.map { ($0, message.id) }
            }, uniquingKeysWith: { first, _ in first })
            let newByIndex = Dictionary(snap.messages.compactMap { message in
                message.sourceIndex.map { ($0, message.id) }
            }, uniquingKeysWith: { first, _ in first })
            guard snap.messages.allSatisfy({ message in
                guard let index = message.sourceIndex, let oldID = oldByIndex[index] else { return true }
                return oldID == message.id
            }), existing.allSatisfy({ message in
                guard let index = message.sourceIndex, index >= snap.olderOffset else { return true }
                return newByIndex[index] == message.id
            }) else { return false }
        }
        let contiguous = oldTail.map { snap.olderOffset <= $0 + 1 } ?? false
        let prefix = contiguous ? existing.filter { ($0.sourceIndex ?? Int.max) < snap.olderOffset } : []
        let prefixIDs = Set(prefix.map(\.id))
        let incomingIDs = Set(snap.tools.map(\.id))
        let prefixTools = buffer.tools.filter { tool in
            !incomingIDs.contains(tool.id) && tool.afterMessageID.map { prefixIDs.contains($0) } == true
        }
        let messages = prefix + snap.messages
        let tools = prefixTools + snap.tools
        let messagesChanged = buffer.messages != messages
        let toolsChanged = buffer.tools != tools
        let newOffset = prefix.isEmpty ? snap.olderOffset : min(olderOffset, snap.olderOffset)
        guard messagesChanged || toolsChanged || buffer.usage != snap.usage ||
              olderOffset != newOffset || cachedHistoryDate != nil else { return true }
        if messagesChanged { buffer.messages = messages }
        if toolsChanged { buffer.tools = tools }
        if buffer.usage != snap.usage { buffer.usage = snap.usage }
        olderOffset = newOffset
        _ = trimLoadedMessages()
        if let first = buffer.messages.first?.sourceIndex {
            olderOffset = max(olderOffset, first)
        }
        if cachedHistoryDate != nil { historyReadActivity = .idle }
        flush()
        return true
    }

    private func applyHistoryContent(_ snap: ChatSnapshot, preserveLoadedOlder: Bool)
        -> (messages: [ChatMessage], tools: [ChatTool]) {
        let wasCached = cachedHistoryDate != nil
        let previousOffset = olderOffset
        var windowTrimmed = false
        let carriedNotices = buffer.notices
        let keepsAccumulator = !wasCached && lastEventID != nil && snap.activeStreamID != nil
            && snap.activeStreamID == streamID && !buffer.terminal
        let (earlierMessages, earlierTools) = historyPrefix(for: snap, source: buffer,
                                                            preserve: preserveLoadedOlder)
        if wasCached || lastEventID == nil || snap.activeStreamID == nil || snap.activeStreamID != streamID || buffer.terminal {
            cancelCheckpointEncoding()
            let previousUsage = wasCached ? nil : buffer.usage
            let wasTerminal = buffer.terminal
            buffer = ChatTranscript()
            buffer.notices = carriedNotices
            buffer.usage = previousUsage
            buffer.messages = earlierMessages + snap.messages
            buffer.tools = earlierTools + snap.tools
            windowTrimmed = trimLoadedMessages()
            if wasTerminal { buffer.terminal = true }
            lastEventID = nil
        }
        buffer.usage = buffer.usage?.merging(snap.usage) ?? snap.usage
        olderOffset = !earlierMessages.isEmpty || keepsAccumulator ? min(previousOffset, snap.olderOffset) : snap.olderOffset
        if windowTrimmed, let first = buffer.messages.first?.sourceIndex {
            olderOffset = max(olderOffset, first)
        }
        if buffer.messages.count < Self.maxLoadedMessages { olderLimitReached = false }
        readOnly = snap.readOnly
        sessionModel = snap.model
        sessionProvider = snap.modelProvider
        return (earlierMessages, earlierTools)
    }

    private func syncIdleHistoryPage(generation: UInt, preserveLoadedOlder: Bool) async {
        do {
            let page = try await api.readHistoryPage(sessionID: sessionID, before: nil)
            guard generation == revision, !Task.isCancelled, !suspended,
                  !runtimeRetired, !running, pendingSend == nil,
                  activeTurnRecovery == nil else { return }
            guard page.sessionID == sessionID else {
                throw ChatCoreError.malformed("history session mismatch")
            }
            let (earlierMessages, earlierTools) = applyHistoryContent(page, preserveLoadedOlder: preserveLoadedOlder)
            confirmedHistoryEnd = page.rawMessageEndIndex
            bindPlaceholderCandidates(in: page)
            var record = ChatHistoryRecord(snapshot: page)
            if !earlierMessages.isEmpty {
                record.messages.insert(contentsOf: earlierMessages, at: 0)
                record.tools.insert(contentsOf: earlierTools, at: 0)
                record.olderOffset = olderOffset
            }
            confirmedHistory = record
            historyStore?.schedule(record)
            retireSynchronizedArchives(in: page)
            if !archivedRunReplies.isEmpty { confirmedHistoryEnd = nil }
            historyFresh = true
            historyLoadFailurePending = false
            authenticationReported = false
            error = nil
            flush()
        } catch {
            guard generation == revision, !Task.isCancelled, !suspended, !runtimeRetired else { return }
            if handleAuthenticationFailure(error) { return }
            historyFresh = false
            historyLoadFailurePending = HistoryLoadFailure.classify(error) == .transient
            recordRuntimeLog(.info, "history", "content-only read failed category=\(Self.runtimeErrorCategory(error))")
            notice = "历史暂未更新，仍可发送消息。"
        }
    }

    private func finishIdleHistoryRead() {
        if let savedAt = cachedHistoryDate {
            historyReadActivity = .cached(savedAt: savedAt, syncing: false)
        } else {
            historyReadActivity = .idle
        }
    }

    private func settleObservedAbsentRun() {
        guard observedRun.isUnknown, activeTurnRecovery == nil,
              pendingSend == nil, streamID == nil else { return }
        switch observedRun {
        case .unknown(let value):
            if let runID = value, !runID.isEmpty {
                settleUnknownRun(runID)
            } else {
                observedRun = .none
            }
        default:
            return
        }
    }

    private func settleUnknownRun(_ runID: String) {
        if let archived = archivedRunReplies.first(where: {
            $0.runID == runID && $0.receipt == nil && $0.outcome != nil
        }), let outcome = archived.outcome {
            awaitingObservedSuccessorOf = nil
            observedRun = .settled(runID: runID, outcome: outcome)
            return
        }
        if let predecessor = awaitingObservedSuccessorOf,
           let archived = archivedRunReplies.first(where: { $0.runID == predecessor }),
           archived.receipt == nil, let outcome = archived.outcome {
            awaitingObservedSuccessorOf = nil
            observedRun = .settled(runID: predecessor, outcome: outcome)
        }
    }

    func applySnapshot(_ snap:ChatSnapshot, preserveLoadedOlder: Bool = false,
                       verifiedTerminalRunID: String? = nil) throws {
        guard snap.sessionID == sessionID else { throw ChatCoreError.malformed("history session mismatch") }
        if snap.activeRunEvidence != .unknown {
            conversationStore.executionAuthorityVerified = true
        }
        if api.separatesRunAndHistory, let receipt = activeTurnRecovery,
           case .active(let other) = snap.activeRunEvidence, other != receipt.runID {
            pauseQueueForRunRecovery()
            notice = "服务端还有其他任务在执行，已保留原消息。"
            probeAcceptedRun(receipt)
            return
        }
        if snap.activeRunEvidence != .absent {
            acceptedHistoryWalk = nil
            pendingHistoryWalk = nil
        }
        if let receipt = activeTurnRecovery, let pending = pendingSend, !submitting,
           receipt.pendingSendID == pending.id, receipt.submissionKey == pending.submissionKey {
            if settleAcceptedReceipt(receipt) {
                settleAcceptedAttachments(pending.attachments.map(\.path))
                if pending.queuedTurnID == nil { clearOriginalDraft(pending.composerText) }
            }
        }
        let settledRunID = activeTurnRecovery == nil && pendingSend == nil
            ? api.settledTerminalRunID(sessionID: sessionID) : nil
        let unknownRunID = snap.activeRunEvidence == .unknown
            ? snap.unavailableRunID : nil
        let alreadySettled = verifiedTerminalRunID != nil ||
            (settledRunID != nil && unknownRunID == settledRunID)
        if snap.activeRunEvidence == .unknown && !alreadySettled {
            latestRecoverySnapshot = nil
            observedRun.observe(.unknown(runID: snap.unavailableRunID))
            pauseQueueForRunRecovery()
            if let unavailable = snap.unavailableRunID {
                unavailableRunStatusID = unavailable
                automaticRecoveryQuiet = false
            }
            let message = unavailableRunStatusID == nil
                ? "回复状态暂时无法确认，已保留消息，不会重复发送。"
                : "这次任务的状态暂不可用，仍可查看消息；正在自动同步。"
            if notice != message { notice = message }
            if unavailableRunStatusID != nil || (buffer.messages.isEmpty && buffer.tools.isEmpty) {
                displayUnverifiedHistory(snap)
            }
            if let receipt = activeTurnRecovery, !submitting {
                probeAcceptedRun(receipt)
            }
            return
        }
        let streamedAssistantPresent = buffer.messages.contains {
            $0.role == "assistant" && $0.id.hasPrefix("streaming:")
        }
        if verifiedTerminalRunID == nil && buffer.terminal && buffer.failure == nil && streamedAssistantPresent &&
           !ChatFinalHistoryGate.canReplace(
               snap, sessionID: sessionID, receipt: activeTurnRecovery,
               streamedAssistantPresent: true, expectedRunID: streamID) {
            if let receipt = activeTurnRecovery,
               streamID == nil || streamID == receipt.runID,
               snap.activeRunEvidence == .absent, !snap.readOnly,
               receipt.terminalStatus != nil ||
                 receipt.historyEnd.map({ snap.olderOffset > $0 }) == true {
                latestRecoverySnapshot = snap
                historyFresh = false
                readOnly = false
                pauseQueueForRunRecovery()
                if receipt.terminalStatus != nil {
                    streamID = nil
                    if receipt.historyEnd.map({ snap.olderOffset <= $0 }) ?? true {
                        probeAcceptedRun(receipt)
                    }
                } else if api.carriesRunSubmissionIdentity {
                    probeAcceptedRun(receipt)
                }
                notice = receipt.terminalStatus != nil
                    ? "回复已结束，正在补齐历史消息。"
                    : "正在同步完整回复。"
                return
            }
            throw ChatCoreError.server("最终历史尚未确认本轮回复，流式内容已保留")
        }
        if verifiedTerminalRunID == nil, let record = lastFinalizedRecord {
            if snap.activeRunEvidence != .absent || record.historyEnd != snap.rawMessageEndIndex ||
                record.headID != snap.messages.last?.id {
                lastFinalizedRecord = nil
                _ = draftStore?.saveRunOutcome(nil)
            }
        }
        latestRecoverySnapshot = snap
        unavailableRunStatusID = nil
        let (earlierMessages, earlierTools) = applyHistoryContent(snap, preserveLoadedOlder: preserveLoadedOlder)
        streamID = snap.activeStreamID
        if snap.activeRunEvidence != .unknown, incompletePendingControlsRunID != snap.activeStreamID {
            incompletePendingControlsRunID = nil
        }
        removePendingApprovals(for: snap.activeStreamID)
        removePendingClarifies(for: snap.activeStreamID)
        historyFresh = true
        switch snap.activeRunEvidence {
        case .absent:
            if activeTurnRecovery?.terminalStatus == nil { observedRun.observe(.none) }
        case .active(let runID):
            observedRun.observe(.active(runID: runID))
        case .unknown:
            break
        }
        if submissionDisposition != .reconciling {
            submissionDisposition = .none
        }
        if localRecordIssues[.activeRun] == nil && localRecordIssues[.pendingSend] == nil &&
            localRecordIssues[.queuedTurns] == nil && !recoveryRecordsUnreadable && !stageCleanupFailed {
            outboxStorageHealth = .ok
        }
        confirmedHistoryEnd = snap.rawMessageEndIndex
        bindPlaceholderCandidates(in: snap)
        if let pending = pendingSend, !submitting {
            switch pending.resolution(in: snap) {
            case .delivered:
                guard acknowledgeDeliveredQueuedTurn(matching: pending) else {
                    submissionDisposition = .acceptedUnretired
                    pendingAbsent = false
                    pauseQueueForRecovery()
                    break
                }
                guard clearPendingSend(expectedID: pending.id) else {
                    submissionDisposition = .acceptedUnretired
                    break
                }
                buffer.messages.removeAll { $0.id == pending.id }
                settleAcceptedAttachments(pending.attachments.map(\.path))
                if pending.queuedTurnID == nil { clearOriginalDraft(pending.composerText) }
            case .absent, .failed:
                let provenAbsent = pending.resolution(in: snap) == .absent
                if provenAbsent && pending.hiddenFromTranscript == true {
                    guard clearPendingSend(expectedID: pending.id) else {
                        submissionDisposition = .acceptedUnretired
                        break
                    }
                    submissionDisposition = .absent
                    notice = nil
                    break
                }
                pendingAbsent = provenAbsent
                submissionDisposition = provenAbsent ? .absent : .awaitingDecision
                let deliveryFound = pendingDeliveryIsVerified
                if !deliveryFound && pending.hiddenFromTranscript != true
                    && !buffer.messages.contains(where: { $0.id == pending.id }) {
                    buffer.messages.append(ChatMessage(id: pending.id, role: "user", content: pending.text,
                        timestamp: pending.createdAt,
                        attachmentPaths: pending.attachments.map(\.path), delivery: .unconfirmed))
                }
                notice = pendingAbsent ? "未找到这条消息，可以选择重试或放弃。"
                    : (deliveryFound ? "历史已确认消息送达，仍需确认任务是否结束。"
                        : "暂时无法确认这条消息是否送达，请稍后同步，不要重复发送。")
            }
        }
        if let receipt = activeTurnRecovery, !submitting, verifiedTerminalRunID != receipt.runID {
            if snap.activeStreamID == receipt.runID {
                if receipt.terminalStatus != nil {
                    historyFresh = false
                    pauseQueueForRunRecovery()
                } else if settleAcceptedReceipt(receipt), pendingSend == nil {
                    outboxStorageHealth = recoveryRecordsUnreadable
                        ? .degraded(reason: "recovery records unreadable") : .ok
                }
            } else if receipt.terminalStatus == nil && !api.carriesRunSubmissionIdentity &&
                        receipt.confirmsCompletion(in: snap) {
                if clearAcceptedTurnRecovery(), pendingSend == nil {
                    submissionDisposition = .none
                    notice = nil
                }
            } else {
                if let outcome = receipt.terminalStatus {
                    observedRun.observe(.settled(runID: receipt.runID, outcome: outcome))
                } else {
                    observedRun.observe(.unknown(runID: receipt.runID))
                }
                pauseQueueForRunRecovery()
                notice = "暂时无法确认回复是否结束，已保留消息，不会重复发送。"
                probeAcceptedRun(receipt)
            }
        }
        if let controls = snap.gatewayPendingControls, let activeRunID = snap.activeStreamID {
            restorePendingControls(controls, runID: activeRunID)
        }
        authenticationReported = false
        historyReadActivity = .idle
        streamActivity = snap.activeStreamID == nil ? .detached : .streaming(connected: false)
        var record = ChatHistoryRecord(snapshot: snap)
        if !earlierMessages.isEmpty {
            record.messages.insert(contentsOf: earlierMessages, at: 0)
            record.tools.insert(contentsOf: earlierTools, at: 0)
            record.olderOffset = olderOffset
        }
        confirmedHistory = record
        historyStore?.schedule(record)
        retireSynchronizedArchives(in: snap)
        if !archivedRunReplies.isEmpty { confirmedHistoryEnd = nil }
        flush()
    }

    var needsAutomaticReconciliation: Bool {
        uncertain || pendingSend != nil || activeTurnRecovery != nil
            || (!historyFresh && historyReadAttempted && archivedRunReplies.isEmpty)
    }

    func scheduleAutomaticReconciliation(immediate: Bool = false) {
        guard !runtimeRetired else { return }
        if immediate || exhaustedUnavailableRunID != unavailableRunStatusID {
            exhaustedUnavailableRunID = nil
        }
        if let unavailable = unavailableRunStatusID, exhaustedUnavailableRunID == unavailable {
            return
        }
        if pendingAbsent && activeTurnRecovery == nil && !reconciling {
            automaticReconciliationTask?.cancel()
            automaticReconciliationTask = nil
            automaticReconciliationTicket = nil
            automaticReconciliationWaiting = false
            automaticRecoveryQuiet = false
            return
        }
        if immediate && automaticReconciliationWaiting {
            automaticReconciliationTask?.cancel()
            automaticReconciliationTask = nil
            automaticReconciliationTicket = nil
            automaticReconciliationWaiting = false
            automaticRecoveryQuiet = false
        }
        guard automaticReconciliationTask == nil, !suspended, !authenticationRequired,
              !stopping, !running, !submitting, !loading, !syncing, !reconciling,
              needsAutomaticReconciliation else { return }
        if pendingSend != nil && pendingAbsent && activeTurnRecovery == nil { return }
        if error != nil && !historyLoadFailurePending && pendingSend == nil &&
            activeTurnRecovery == nil && reapedTransportRunID == nil { return }
        let runID = activeTurnRecovery?.runID
        let pendingID = pendingSend?.id
        let ticket = UUID()
        automaticReconciliationTicket = ticket
        automaticRecoveryQuiet = unavailableRunStatusID == nil
        automaticReconciliationTask = RecoveryScheduler.shared.startOwner(key: recoveryOwnerKey, ticket: ticket,
            onFinish: { [weak self] in
                guard let self, self.automaticReconciliationTicket == ticket else { return }
                self.automaticReconciliationTask = nil
                self.automaticReconciliationTicket = nil
                self.automaticReconciliationWaiting = false
                self.automaticRecoveryQuiet = false
            }) { [weak self] in
            guard let self else { return }
            let began = DispatchTime.now().uptimeNanoseconds
            var attempt = 0
            var failures = 0
            var unavailableID: String?
            var unavailableAttempts = 0
            #if !canImport(SwiftUI)
            var lastDeepHistoryEnd: Int?
            var lastDeepAttemptAt: UInt64?
            #endif
            while !Task.isCancelled && self.automaticReconciliationTicket == ticket {
                let delay: UInt64 = immediate && attempt == 0 ? 0
                    : self.automaticReconciliationDelay(attempt: attempt, failures: failures)
                let jitteredDelay = delay >= 1_000_000_000
                    ? delay + UInt64.random(in: 0...(delay / 10))
                    : delay
                self.automaticReconciliationWaiting = true
                do { try await Task.sleep(nanoseconds: jitteredDelay) } catch { return }
                guard !Task.isCancelled, self.automaticReconciliationTicket == ticket else { return }
                self.automaticReconciliationWaiting = false
                if DispatchTime.now().uptimeNanoseconds - began >= 20_000_000_000 {
                    self.automaticRecoveryQuiet = false
                }
                guard !self.suspended, !self.authenticationRequired, !self.stopping,
                      (self.activeTurnRecovery?.runID == runID ||
                       (runID != nil && self.activeTurnRecovery == nil)),
                      (self.pendingSend?.id == pendingID ||
                       (pendingID != nil && self.pendingSend == nil)) else { return }
                if self.running || !self.needsAutomaticReconciliation { return }
                if self.pendingAbsent && self.activeTurnRecovery == nil { return }
                if self.error != nil && !self.historyLoadFailurePending &&
                    self.pendingSend == nil && self.activeTurnRecovery == nil &&
                    self.reapedTransportRunID == nil { return }
                if self.loading || self.syncing || self.reconciling || self.submitting ||
                    self.loadingOlder || self.streamTask != nil || self.activeRunProbeTask != nil ||
                    self.historyContentReadGeneration == self.revision {
                    attempt += 1
                    continue
                }
                if self.pendingSend != nil {
                    if await self.attemptAutomaticKeyedPendingReplay() { return }
                    _ = await self.reconcilePending()
                } else if let active = self.reapedTransportRunID,
                          self.streamID == active, self.activeTurnRecovery?.runID == active,
                          self.activeTurnRecovery?.terminalStatus == nil,
                          self.unavailableRunStatusID == nil, attempt % 5 != 0 {
                    self.latestRecoverySnapshot = nil
                    await self.settleReapedRunTransport(active: active, generation: self.revision)
                } else {
                    await self.refresh(silent: true, preserveLoadedOlder: true)
                }
                if self.error != nil || self.historyLoadFailurePending {
                    failures = min(failures + 1, 64)
                } else {
                    failures = 0
                }
                guard !Task.isCancelled, self.automaticReconciliationTicket == ticket,
                      !self.suspended, !self.authenticationRequired, !self.stopping,
                      (self.activeTurnRecovery?.runID == runID ||
                       (runID != nil && self.activeTurnRecovery == nil)),
                      (self.pendingSend?.id == pendingID ||
                       (pendingID != nil && self.pendingSend == nil)) else { return }
                if let probe = self.activeRunProbeTask { await probe.value }
                guard !Task.isCancelled, self.automaticReconciliationTicket == ticket,
                      !self.suspended, !self.stopping, !self.authenticationRequired,
                      (self.activeTurnRecovery?.runID == runID ||
                       (runID != nil && self.activeTurnRecovery == nil)),
                      (self.pendingSend?.id == pendingID ||
                       (pendingID != nil && self.pendingSend == nil)) else { return }
                #if !canImport(SwiftUI)
                let now = DispatchTime.now().uptimeNanoseconds
                if !self.usesProtectedRunArchive, self.activeTurnRecovery != nil && !self.running && self.error == nil,
                   let latest = self.latestRecoverySnapshot, latest.activeRunEvidence == .absent,
                   self.acceptedHistoryWalk.map({ !$0.complete && $0.matchesHead(latest) }) == true ||
                    lastDeepHistoryEnd != latest.rawMessageEndIndex ||
                    lastDeepAttemptAt.map({ now - $0 >= self.automaticDeepRecoveryRetryNanoseconds }) != false {
                    lastDeepHistoryEnd = latest.rawMessageEndIndex
                    lastDeepAttemptAt = now
                    _ = await self.reconcileLongAcceptedRun()
                }
                #endif
                if self.running || !self.needsAutomaticReconciliation { return }
                if self.pendingAbsent && self.activeTurnRecovery == nil { return }
                if let missing = self.unavailableRunStatusID {
                    if unavailableID != missing {
                        unavailableID = missing
                        unavailableAttempts = 0
                    }
                    unavailableAttempts += 1
                    if unavailableAttempts >= self.automaticUnavailableProbeLimit {
                        self.exhaustedUnavailableRunID = missing
                        self.automaticRecoveryQuiet = false
                        self.notice = "暂未取得任务状态，已保留消息。可手动同步状态。"
                        self.recordRuntimeLog(.info, "run-status", "unavailable recovery budget exhausted")
                        return
                    }
                } else {
                    unavailableID = nil
                    unavailableAttempts = 0
                }
                attempt += 1
            }
        }
    }

    func probeAcceptedRun(_ receipt: ActiveTurnRecovery) {
        guard activeRunProbeRunID != receipt.runID || activeRunProbeTask == nil else { return }
        guard !suspended, !submitting, !stopping, !authenticationRequired else { return }
        activeRunProbeTask?.cancel()
        activeRunProbeRunID = receipt.runID
        let ticket = UUID()
        activeRunProbeTicket = ticket
        let generation = revision
        activeRunProbeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeRunProbeTicket == ticket {
                    self.activeRunProbeTask = nil
                    self.activeRunProbeRunID = nil
                    self.activeRunProbeTicket = nil
                    if self.needsAutomaticReconciliation {
                        self.scheduleAutomaticReconciliation()
                    }
                }
            }
            do {
                let result: ActiveRunProbe
                if let terminal = receipt.terminalStatus { result = .terminal(terminal) }
                else {
                    result = try await self.recoveryProbe(
                        sessionID: self.sessionID, runID: receipt.runID)
                }
                guard generation == self.revision, !Task.isCancelled,
                      !self.suspended,
                      self.activeTurnRecovery == receipt else { return }
                switch result {
                case .alive:
                    if self.reapedTransportRunID == receipt.runID {
                        self.lockDownRunStatus("任务仍在执行，结果将自动同步。",
                            because: .run(.active(runID: receipt.runID)))
                        return
                    }
                    self.streamID = receipt.runID
                    let settled = self.settleAcceptedReceipt(receipt)
                    self.observedRun.observe(.active(runID: receipt.runID))
                    if self.pendingSend == nil {
                        self.submissionDisposition = .none
                    } else {
                        self.submissionDisposition = self.pendingAbsent ? .absent : .awaitingDecision
                    }
                    if settled && !self.recoveryRecordsUnreadable && !self.stageCleanupFailed {
                        self.outboxStorageHealth = .ok
                    } else {
                        self.outboxStorageHealth = .degraded(reason: settled
                            ? "recovery records unreadable" : "accepted receipt not settled")
                    }
                    self.attach(streamID: receipt.runID)
                    if !self.uncertain {
                        self.resumeQueueAfterRecovery()
                        self.notice = nil
                    } else { self.pauseQueueForRunRecovery() }
                case .terminal(let outcome):
                    guard !self.running, self.streamTask == nil,
                          self.streamID == nil || self.streamID == receipt.runID else { return }
                    self.observedRun.observe(.settled(runID: receipt.runID, outcome: outcome))
                    self.pauseQueueForRecovery()
                    guard self.rememberTerminalStatus(runID: receipt.runID, outcome: outcome) else {
                        self.outboxStorageHealth = .degraded(reason: "terminal status not recorded")
                        return
                    }
                    self.streamID = nil
                    if self.usesProtectedRunArchive {
                        if !self.finalizeArchivedRun(runID: receipt.runID, outcome: outcome) {
                            self.notice = "回复已结束，暂时无法保存最后的消息。"
                        }
                        return
                    }
                    #if !canImport(SwiftUI)
                    guard let terminalReceipt = self.activeTurnRecovery else { return }
                    do {
                        let finalHistory = try await self.readDeliveryEvidenceHead()
                        guard generation == self.revision, !Task.isCancelled, !self.suspended,
                              self.activeTurnRecovery == terminalReceipt else { return }
                        guard finalHistory.sessionID == self.sessionID,
                              finalHistory.activeRunEvidence == .absent, !finalHistory.readOnly else {
                            self.historyFresh = false
                            self.notice = "任务已结束，最后的回复尚未完整同步。"
                            return
                        }
                        _ = try self.settleFixtureRunFromHistory(finalHistory, runID: receipt.runID,
                            outcome: outcome)
                    } catch {
                        guard generation == self.revision, !Task.isCancelled,
                              self.activeTurnRecovery == terminalReceipt else { return }
                        if self.handleAuthenticationFailure(error) { return }
                        self.historyFresh = false
                        self.notice = "任务已结束，但最后的回复同步失败，请稍后重试。"
                    }
                    #endif
                case .unresolved:
                    guard self.streamID == nil || self.streamID == receipt.runID else { return }
                    self.unavailableRunStatusID = receipt.runID
                    self.automaticRecoveryQuiet = false
                    self.observedRun.observe(.unknown(runID: receipt.runID))
                    self.pauseQueueForRunRecovery()
                    if self.streamID != nil || self.streamTask != nil || self.running {
                        self.revision &+= 1
                        self.streamTask?.cancel()
                        self.streamTask = nil
                        self.streamID = nil
                    }
                    self.streamActivity = .detached
                    self.notice = "这次任务的状态暂不可用，仍可查看消息；正在自动同步。"
                case .unknown:
                    self.observedRun.observe(.unknown(runID: receipt.runID))
                    self.pauseQueueForRunRecovery()
                    self.notice = "暂时无法确认回复是否结束，已保留消息，不会重复发送。"
                }
            } catch {
                guard generation == self.revision, !Task.isCancelled,
                      self.activeTurnRecovery == receipt else { return }
                if self.handleAuthenticationFailure(error) { return }
                self.observedRun.observe(.unknown(runID: receipt.runID))
                self.pauseQueueForRunRecovery()
                self.notice = "回复状态同步失败，请稍后重试，不会重复发送。"
            }
        }
    }

    func cancelArchiveBackfill() {
        archiveBackfillTicket = nil
        archiveBackfillTask?.cancel()
        archiveBackfillTask = nil
    }

    func scheduleArchiveBackfill() {
        guard archiveBackfillTask == nil, historyContentReadGeneration != revision,
              !archivedRunReplies.isEmpty,
              !runtimeRetired, !suspended, !readOnly, !uncertain,
              dispatchIdle, !reconciling, pendingSend == nil,
              activeTurnRecovery == nil else { return }
        let ticket = UUID()
        let generation = revision
        archiveBackfillTicket = ticket
        archiveBackfillTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.archiveBackfillTicket == ticket {
                    self.archiveBackfillTicket = nil
                    self.archiveBackfillTask = nil
                }
            }
            let delays: [UInt64] = [1, 2, 4, 8, 15, 30, 60]
            var attempt = 0
            var historyCoverage = HistorySyncCoordinator.Progress()
            while attempt < 12 && !Task.isCancelled && self.archiveBackfillTicket == ticket {
                do { try await Task.sleep(nanoseconds: delays[min(attempt, delays.count - 1)] * 1_000_000_000) }
                catch { return }
                guard self.revision == generation, !self.runtimeRetired, !self.suspended,
                      self.dispatchIdle, !self.reconciling, self.pendingSend == nil,
                      self.activeTurnRecovery == nil, !self.uncertain,
                      !self.archivedRunReplies.isEmpty else { return }
                do {
                    let head = try await self.api.readHistoryPage(sessionID: self.sessionID, before: nil)
                    guard self.archiveBackfillTicket == ticket, self.revision == generation,
                          !Task.isCancelled, head.sessionID == self.sessionID, !head.readOnly else { return }
                    let earliest = self.archivedRunReplies.map { $0.receipt?.historyEnd ?? 0 }.min()
                    let snap = try await HistorySyncCoordinator.cover(head: head, earliest: earliest,
                        progress: &historyCoverage) {
                        id, before in
                        try await self.api.readHistoryPage(sessionID: id, before: before)
                    }
                    guard self.archiveBackfillTicket == ticket, self.revision == generation,
                          !Task.isCancelled, self.dispatchIdle, !self.reconciling,
                          self.pendingSend == nil, self.activeTurnRecovery == nil,
                          snap.sessionID == self.sessionID, !snap.readOnly else { return }
                    guard self.displayUnverifiedHistory(snap) else {
                        attempt += 1
                        continue
                    }
                    self.retireSynchronizedArchives(in: snap)
                    self.confirmedHistoryEnd = self.archivedRunReplies.isEmpty ? snap.rawMessageEndIndex : nil
                    var record = ChatHistoryRecord(snapshot: snap)
                    record.messages = self.buffer.messages
                    record.tools = self.buffer.tools
                    record.olderOffset = self.olderOffset
                    self.confirmedHistory = record
                    self.historyStore?.schedule(record)
                    self.historyFresh = self.archivedRunReplies.isEmpty
                    self.flush()
                    if self.archivedRunReplies.isEmpty { return }
                } catch {
                    guard self.archiveBackfillTicket == ticket, self.revision == generation,
                          !Task.isCancelled else { return }
                    if self.handleAuthenticationFailure(error) { return }
                }
                attempt += 1
            }
        }
    }

    func flush() {
        publishTask?.cancel()
        publishTask = nil
        transcript = conversationStore.projectedPresentation()
        reasoning = buffer.reasoning
        scheduleArchiveBackfill()
    }

    private func schedulePublication(generation:UInt) {
        guard publishTask == nil else { return }
        publishTask = Task { [weak self] in
            await Task.yield()
            guard let self, generation == self.revision, !Task.isCancelled else { return }
            self.flush()
        }
    }

    func attach(streamID:String, recoverBudget: Int = 3) {
        guard !runtimeRetired else { return }
        streamTask?.cancel()
        publishTask?.cancel()
        publishTask = nil
        revision &+= 1
        let generation = revision
        suspended = false
        historyReadActivity = .idle
        streamActivity = .streaming(connected: false)
        observedRun.observe(.active(runID: streamID))
        streamTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == revision {
                    self.streamTask = nil
                    if self.streamActivity != .detached && !self.stopping {
                        self.streamActivity = .streaming(connected: false)
                    }
                    self.reconciling = false
                    if self.needsAutomaticReconciliation {
                        self.scheduleAutomaticReconciliation()
                    }
                }
            }
            var active = streamID
            var retries = 0
            var resubscribed = 0
            var terminalOutcome: RunTerminalStatus?
            var terminalOutput: String?
            var terminalEvidenceSaved = false
            while generation == revision && !Task.isCancelled {
                do {
                    try await api.streamNativeTurn(streamID:active,lastEventID:lastEventID) { frame in
                        guard self.accepts(self.runContext(for: active, generation: generation)),
                              !Task.isCancelled else { return true }
                        if !self.streamConnected {
                            self.recordRuntimeLog(.info, "stream", "connected stream=\(active) resumed=\(self.lastEventID != nil)")
                        }
                        let wasReconnecting = self.reconnecting
                        if !self.streamConnected && !self.stopping {
                            self.streamActivity = .streaming(connected: true)
                        }
                        if wasReconnecting {
                            self.notice = nil
                            self.error = nil
                        }
                        let prefix: (messages: [ChatMessage], tools: [ChatTool])
                        if frame.event == "done" {
                            let snapshot = try ChatSnapshot(data: Data(frame.data.utf8))
                            guard snapshot.sessionID == self.sessionID else { throw ChatCoreError.malformed("done session mismatch") }
                            prefix = self.historyPrefix(for: snapshot, source: self.buffer, preserve: true)
                        } else { prefix = ([], []) }
                        try self.buffer.apply(frame)
                        if !prefix.messages.isEmpty {
                            self.buffer.messages.insert(contentsOf: prefix.messages, at: 0)
                            self.buffer.tools.insert(contentsOf: prefix.tools, at: 0)
                            self.trimLoadedMessages()
                        }
                        self.lastEventID = self.buffer.lastEventID
                        if frame.event == "replay_truncated" {
                            self.cancelCheckpointEncoding()
                            self.lastEventID = nil
                            self.buffer.lastEventID = nil
                            _ = self.draftStore?.saveCheckpoint(nil)
                            self.observedRun.observe(.unknown(runID: self.streamID ?? active))
                            self.pauseQueueForRunRecovery()
                            self.notice = "连接已中断，消息和待处理请求已保留。新消息可以先保存。"
                        }
                        if frame.event == "approval" {
                            let runID = self.streamID ?? active
                            if let pending = ChatPendingApproval.make(from: frame, runID: runID) {
                                let isNew = self.upsertPendingApproval(pending)
                                self.notice = nil
                                if isNew {
                                    self.onApprovalArrived?(self.sessionID, pending.requestID)
                                }
                            } else {
                                self.notice = "服务端未提供可操作的审批信息，暂时无法在这里审批。"
                            }
                        } else if frame.event == "approval_resolved" {
                            if let resolved = (try? JSONSerialization.jsonObject(with: Data(frame.data.utf8))) as? [String: Any],
                               let requestID = resolved["request_id"] as? String {
                                let runID = self.streamID ?? active
                                self.removePendingApproval(requestID: requestID, runID: runID,
                                    generation: resolved["execution_generation"] as? Int)
                            }
                        } else if frame.event == "clarify" {
                            let runID = self.streamID ?? active
                            if let pending = ChatPendingClarify.make(from: frame, runID: runID) {
                                let isNew = self.upsertPendingClarify(pending)
                                self.notice = nil
                                if isNew {
                                    self.onClarifyArrived?(self.sessionID, pending.requestID)
                                }
                            } else {
                                self.notice = "服务端未提供可操作的补充信息请求，暂时无法在这里回答。"
                            }
                        } else if frame.event == "clarify_resolved" {
                            if let resolved = (try? JSONSerialization.jsonObject(with: Data(frame.data.utf8))) as? [String: Any],
                               let requestID = resolved["request_id"] as? String {
                                self.removePendingClarify(requestID: requestID, runID: self.streamID ?? active,
                                    generation: resolved["execution_generation"] as? Int)
                            }
                        }
                        if frame.event == "approval_resolved" {
                            self.noteRunRecoveryState()
                        }
                        if frame.id != nil && !self.buffer.terminal {
                            self.persistRecoveryCheckpoint(force: ["approval", "approval_resolved", "clarify", "clarify_resolved"].contains(frame.event))
                        }
                        if self.buffer.terminal {
                            terminalOutcome = RunTerminalEvidence.outcome(of: frame)
                            if let outcome = terminalOutcome {
                                terminalEvidenceSaved = self.rememberTerminalStatus(runID: active,
                                    outcome: outcome, explicitlyEmptyReply: RunTerminalEvidence.explicitlyEmptyReply(frame))
                                if terminalEvidenceSaved {
                                    if let body = (try? JSONSerialization.jsonObject(with: Data(frame.data.utf8))) as? [String: Any] {
                                        terminalOutput = body["output"] as? String
                                    }
                                    self.observedRun.observe(.settled(runID: active, outcome: outcome))
                                }
                                self.clearApproval()
                            }
                            let failure = self.buffer.failure
                            self.recordRuntimeLog(
                                failure == nil ? .info : .error, "stream",
                                "terminal outcome=\(terminalOutcome?.rawValue ?? "unverified") failure=\(failure != nil)")
                            self.flush()
                            if self.stopping {
                                self.notice = "正在确认回复是否已停止，并同步最后的消息。"
                                return true
                            }
                            self.streamActivity = .detached
                            self.reconciling = true
                            self.error = self.buffer.failure
                            return true
                        }
                        self.schedulePublication(generation:generation)
                        return false
                    }
                } catch {
                    guard generation == revision, !Task.isCancelled else { return }
                    if handleAuthenticationFailure(error) { return }
                    if HistoryLoadFailure.isRunTransportGone(error) {
                        await settleReapedRunTransport(active: active, generation: generation)
                        return
                    }
                    self.recordRuntimeLog(.warning, "stream", "interrupted category=\(Self.runtimeErrorCategory(error))")
                    self.error = HermesErrorPresentation.userMessage(for: error)
                }
                guard generation == revision, !Task.isCancelled else { return }
                if buffer.terminal {
                    if stopping {
                        if stopAcknowledged {
                            await verifyPendingStop()
                            if stopping { scheduleStopStatusPolling() }
                        }
                        return
                    }
                    guard let outcome = terminalOutcome, terminalEvidenceSaved else {
                        await settleReapedRunTransport(active: active, generation: generation)
                        return
                    }
                    let terminalFailure = buffer.failure
                    if usesProtectedRunArchive {
                        if finalizeArchivedRun(runID: active, outcome: outcome,
                            output: terminalOutput, restoreAutomaticQueue: true) {
                            error = terminalFailure
                            if outcome == .completed {
                                completedReplies &+= 1
                                pendingSlashCommand = nil
                            }
                        } else {
                            reconciling = false
                            streamActivity = .detached
                            pauseQueueForRecovery()
                            scheduleAutomaticReconciliation()
                        }
                        return
                    }
                    #if !canImport(SwiftUI)
                    await settleFixtureStreamTerminal(runID: active, generation: generation,
                        outcome: outcome, failure: terminalFailure)
                    #endif
                    return
                }
                if stopping {
                    notice = "已请求停止，但连接中断，正在确认回复状态。"
                    return
                }
                var recovered = false
                while retries < 3 && !recovered {
                    retries += 1
                    self.recordRuntimeLog(.info, "stream", "recover attempt=\(retries)")
                    streamActivity = .reconnecting
                    notice = "连接中断，正在恢复后台状态（不会重发消息）。"
                    do {
                        try await Task.sleep(nanoseconds:UInt64(retries) * 100_000_000)
                        guard generation == revision, !Task.isCancelled else { return }
                        let snap = try await readDeliveryEvidenceHead()
                        guard generation == revision, !Task.isCancelled else { return }
                        let trackingAccepted = activeTurnRecovery != nil
                        try applySnapshot(snap, preserveLoadedOlder: true)
                        error = nil
                        if trackingAccepted, activeTurnRecovery == nil, !uncertain,
                           snap.activeStreamID == nil {
                            notice = nil
                            streamActivity = .detached
                            return
                        }
                        if let next = snap.activeStreamID {
                            active = next
                            recovered = true
                            self.recordRuntimeLog(.info, "stream", "recovered stream=\(next)")
                            resubscribed += 1
                            guard resubscribed <= 3 else {
                                self.recordRuntimeLog(.error, "stream",
                                    "resubscribe gave no frames stream=\(next)")
                                streamActivity = .detached
                                observedRun.observe(.unknown(runID: active))
                                notice = "网络不稳定，暂时无法确认回复是否结束。请同步状态，不会重复发送。"
                                return
                            }
                            break
                        } else {
                            if !uncertain && activeTurnRecovery == nil && snap.confirmsRunFinished(afterRawIndex: activeTurnHistoryBoundary) {
                                error = nil
                                notice = nil
                                streamActivity = .detached
                                return
                            }
                            error = nil
                            notice = "连接已恢复，上一条回复状态尚未确认，已暂停队列。"
                            streamActivity = .detached
                            observedRun.observe(.unknown(runID: active))
                            return
                        }
                    } catch {
                        guard generation == revision, !Task.isCancelled else { return }
                        if handleAuthenticationFailure(error) { return }
                        self.error = HermesErrorPresentation.userMessage(for: error)
                    }
                }
                if !recovered {
                    self.recordRuntimeLog(.error, "stream", "recover exhausted retries=\(retries)")
                    streamActivity = .detached
                    observedRun.observe(.unknown(runID: active))
                    notice = "连接中断后，暂时无法确认回复是否结束。请同步状态，不会重复发送。"
                    return
                }
            }
        }
        requestOutboxDispatch()
    }

    func settleReapedRunTransport(active: String, generation: UInt) async {
        guard accepts(runContext(for: active, generation: generation)), !Task.isCancelled else { return }
        if stopping {
            await verifyPendingStop()
            return
        }
        reapedTransportRunID = active
        self.recordRuntimeLog(.warning, "stream", "transport unavailable; read-only status recovery")
        self.error = nil
        let unconfirmed = "暂未取得最新结果，将自动同步；消息不会重复发送。"
        do {
            let probe: ActiveRunProbe
            if let receipt = activeTurnRecovery, receipt.runID == active,
               let terminal = receipt.terminalStatus { probe = .terminal(terminal) }
            else { probe = try await recoveryProbe(sessionID: sessionID, runID: active) }
            guard accepts(runContext(for: active, generation: generation)), !Task.isCancelled else { return }
            switch probe {
            case .alive:
                lockDownRunStatus("任务仍在执行，结果将自动同步。",
                                  because: .run(.active(runID: active)))
            case .terminal(let outcome):
                guard rememberTerminalStatus(runID: active, outcome: outcome) else {
                    lockDownRunStatus(unconfirmed,
                        because: .storeDegraded(reason: "terminal status not recorded"))
                    return
                }
                observedRun.observe(.settled(runID: active, outcome: outcome))
                if usesProtectedRunArchive {
                    if !finalizeArchivedRun(runID: active, outcome: outcome) {
                        streamActivity = .detached
                        notice = "回复已结束，暂时无法保存最后的消息。"
                        scheduleAutomaticReconciliation()
                    }
                    return
                }
                #if !canImport(SwiftUI)
                let snap = try await readDeliveryEvidenceHead()
                guard accepts(runContext(for: active, generation: generation)), !Task.isCancelled else { return }
                guard !stopping, snap.sessionID == sessionID, !snap.readOnly,
                      snap.activeRunEvidence == .absent else {
                    lockDownRunStatus(unconfirmed, because: .historyPending)
                    return
                }
                if try settleFixtureRunFromHistory(snap, runID: active, outcome: outcome) {
                    self.error = nil
                    streamActivity = .detached
                } else {
                    lockDownRunStatus("最终内容仍在同步，确认前不会重新发送。",
                                      because: .historyPending)
                }
                #endif
            case .unresolved:
                unavailableRunStatusID = active
                automaticRecoveryQuiet = false
                lockDownRunStatus("服务暂时找不到原任务，消息已保留。可重新同步或新建会话。",
                                  because: .run(.unknown(runID: active)))
            case .unknown:
                lockDownRunStatus(unconfirmed, because: .run(.unknown(runID: active)))
            }
        } catch {
            guard accepts(runContext(for: active, generation: generation)), !Task.isCancelled else { return }
            if handleAuthenticationFailure(error) { return }
            self.error = HermesErrorPresentation.userMessage(for: error)
            lockDownRunStatus(unconfirmed, because: .run(.unknown(runID: active)))
        }
    }

    private func lockDownRunStatus(_ message: String, because fact: RunStatusLockdown) {
        guard !stopping else { return }
        streamActivity = .detached
        switch fact {
        case .run(let state):
            observedRun.observe(state)
            pauseQueueForRunRecovery()
        case .storeDegraded(let reason):
            outboxStorageHealth = .degraded(reason: reason)
            pauseQueueForRecovery()
        #if !canImport(SwiftUI)
        case .historyPending:
            historyFresh = false
            pauseQueueForRecovery()
        #endif
        }
        notice = message
        scheduleAutomaticReconciliation()
    }

    func resumeForeground() async {
        guard !runtimeRetired else { return }
        if stopping {
            suspended = false
            await verifyPendingStop()
            if stopping { scheduleStopStatusPolling() }
            return
        }
        if streamTask != nil { return }
        await refresh(silent: !transcript.messages.isEmpty, preserveLoadedOlder: true)
        noteRunRecoveryState()
        scheduleAutomaticReconciliation(immediate: true)
    }

    func refresh(silent: Bool = false, preserveLoadedOlder: Bool = false,
                 resetReconciling: Bool = true) async {
        guard !runtimeRetired, !resetReconciling || !reconciling,
              historyContentReadGeneration != revision else { return }
        cancelArchiveBackfill()
        if stopping {
            suspended = false
            await verifyPendingStop()
            if stopping { scheduleStopStatusPolling() }
            return
        }
        if submitting { resumeRequested = true; return }
        guard !loading, !syncing else { return }
        publishTask?.cancel()
        publishTask = nil
        activeRunProbeTask?.cancel()
        activeRunProbeTask = nil
        activeRunProbeRunID = nil
        activeRunProbeTicket = nil
        revision &+= 1
        streamTask?.cancel()
        streamTask = nil
        if reconnecting { streamActivity = .detached }
        await load(silent: silent, preserveLoadedOlder: preserveLoadedOlder,
                   allowWhileReconciling: !resetReconciling)
    }

    func disconnect() {
        persistRecoveryCheckpoint(force: true)
        outboxAttachmentDelivery.cancel()
        cancelCheckpointEncoding()
        archiveBackfillTicket = nil
        archiveBackfillTask?.cancel()
        automaticReconciliationTask?.cancel()
        activeRunProbeTask?.cancel()
        publishTask?.cancel()
        streamTask?.cancel()
        stopStatusPollTask?.cancel()
        automaticReconciliationTask = nil
        automaticReconciliationTicket = nil
        automaticReconciliationWaiting = false
        automaticRecoveryQuiet = false
        suspended = true
        flush()
        if let historyStore { Task { await historyStore.flush() } }
        resumeRequested = false
        publishTask = nil
        activeRunProbeTask = nil
        activeRunProbeRunID = nil
        activeRunProbeTicket = nil
        revision &+= 1
        streamTask = nil
        stopStatusPollTask = nil
        stopStatusPollTicket = nil
        if let savedAt = cachedHistoryDate {
            historyReadActivity = .cached(savedAt: savedAt, syncing: false)
        } else {
            historyReadActivity = .idle
        }
        if streamActivity != .detached && !stopping {
            streamActivity = .streaming(connected: false)
        }
    }
}
