import Foundation

/// `lockDownRunStatus` 的锁因。三个 case 对应独立的执行、存储与内容事实，
/// 调用方必须说明自己锁的是哪个事实。
private enum RunStatusLockdown {
    /// A：服务端对 Run 的权威状态。
    case run(GatewayRunObservation)
    /// C：本地持久化失败。
    case storeDegraded(reason: String)
    /// D：历史没追上（不参与发送判定的那一类）。
    case historyPending
}

extension NativeChatModel {

    /// Display-only preflight for first paint: no network, POST, stream
    /// attachment or authority to send. Also used by normal load().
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
        // The cache is intentionally bounded. Never present missing tool IDs
        // as proof that the server history contains no other tools.
        if cached.uncachedToolCount > 0 && notice == nil {
            notice = "本地尚缺 \(cached.uncachedToolCount) 项工具记录，联网后可同步。"
        }
        olderOffset = max(cached.olderOffset, buffer.messages.first?.sourceIndex ?? cached.olderOffset)
        sessionModel = cached.model
        readOnly = true
        streamID = nil
        lastEventID = nil
        historyReadActivity = .cached(savedAt: cached.savedAt, syncing: loading || syncing)
        flush()
    }

    /// `allowWhileReconciling` 供 `reconcilePending()` 的核对 GET 使用：
    /// 那个 GET 自己就是置起 `reconciling` 的人，不能被同一个标志挡住。
    func load(silent: Bool = false, preserveLoadedOlder: Bool = false,
              allowWhileReconciling: Bool = false) async {
        guard !runtimeRetired else { return }
        // A detached presentation may reopen while STOP is waiting for its
        // exact Run even after SSE was torn down. Loading ordinary history
        // must never replace that STOP-owned phase.
        if stopping {
            suspended = false
            await verifyPendingStop()
            if stopping { scheduleStopStatusPolling() }
            return
        }
        if submitting { resumeRequested = true; return }
        guard !syncing, !loading, historyContentReadGeneration != revision else { return }
        // A-07：核对流程自己持有 `reconciling`，只有它能带 allowWhileReconciling 进来。
        guard allowWhileReconciling || !reconciling else { return }
        if running && streamTask != nil { return }
        restoreUnreadableRecoveryRecords()
        restoreKeyedQueuedPendingIfNeeded()
        // A previous idle snapshot must never serve as proof for this GET.
        latestRecoverySnapshot = nil
        publishTask?.cancel()
        publishTask = nil
        activeRunProbeTask?.cancel()
        activeRunProbeTask = nil
        activeRunProbeRunID = nil
        activeRunProbeTicket = nil
        revision &+= 1
        let generation = revision
        suspended = false
        // 正在显示磁盘历史时**不能**改成 `.loading`：那样会丢掉「当前显示的是
        // 缓存」这个事实，而 `applySnapshot` 正靠它决定丢弃过期的 model/usage
        // 元数据（缓存里存的是上次快照的值，联网后必须被权威值替换而不是合并）。
        // 保持 `.cached(syncing: true)` 也更符合界面语义：内容可见、正在核对。
        // No stream request owns this refresh. Preserve the cached-content
        // marker while starting the independent authority/content read.
        streamActivity = .detached
        authenticationRequired = false
        if let savedAt = cachedHistoryDate {
            historyReadActivity = .cached(savedAt: savedAt, syncing: true)
        } else {
            historyReadActivity = silent ? .refresh : .initial
        }
        error = nil
        // 只清「本次 load 自己置起的」过渡态。若 load 过程中已挂上流
        // （`.streaming`）或仍在显示缓存（`.cached`），那不是本函数该收的尾。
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
        // The page may prewarm and paint this same scoped history before GET.
        // One-shot per model; the authoritative request remains mandatory.
        await warmupCachedHistory()
        guard generation == revision, !Task.isCancelled else { return }
        var independentRunEvidence: SessionRunEvidence?
        do {
            let snap: ChatSnapshot
            if api.separatesRunAndHistory {
                let run = try await recoveryRunEvidence()
                guard generation == revision, !Task.isCancelled, !suspended,
                      run.sessionID == sessionID else { return }
                independentRunEvidence = run
                // Record execution observations before any potentially slow
                // message request. A mismatching accepted receipt still owns
                // its own exact recovery; another run cannot replace it.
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
                    // The preceding observed Run was already independently
                    // archived with exact terminal authority. This GET is
                    // checking for a successor, not inferring its completion.
                    if observedRun == .unknown(runID: nil), activeTurnRecovery == nil,
                       pendingSend == nil, streamID == nil,
                       let predecessor = awaitingObservedSuccessorOf,
                       let archived = archivedRunReplies.first(where: { $0.runID == predecessor }),
                       archived.receipt == nil, let outcome = archived.outcome {
                        awaitingObservedSuccessorOf = nil
                        observedRun = .settled(runID: predecessor, outcome: outcome)
                    }
                    // Otherwise absence of a local index is not proof of completion.
                    break
                }
                recordRuntimeLog(.info, "run-status", "source=GET status=\(run.serverStatus ?? "no-verified-status")")
                // Recover a crash between explicit missing-Run release and
                // protected receipt retirement, without another mutation.
                if let receipt = activeTurnRecovery, run.evidence == .absent,
                   api.wasMissingRunReleased(sessionID: sessionID, runID: receipt.runID),
                   finalizeArchivedRun(runID: receipt.runID, outcome: receipt.terminalStatus,
                       userConfirmedEnded: true), !readOnly { return }
                // A verified terminal must be handed off even if the
                // following messages request fails or stalls indefinitely.
                // A different explicitly active Run is never cleared here.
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
                        // The display-only owner will continue backfill.
                        // Never keep the composer waiting on a final GET.
                        if !readOnly { return }
                    }
                }
                // Once a previously authorized session has an exact settled
                // Run and no outstanding transaction, message I/O cannot
                // own its composer. A new POST invalidates this page by revision.
                if run.evidence == .absent,
                   !readOnly, !(observedRun.isActive || unresolvedExecutionOrDelivery), !recoveryRecordsUnreadable,
                   activeTurnRecovery == nil, pendingSend == nil, !reconciling,
                   !sendingWhileRunning, streamID == nil {
                    // A known writable, locally idle session has completed
                    // its execution read. Content GET is an independent
                    // operation; it cannot make this Run unknown or delay
                    // the first Outbox dispatch until its response arrives.
                    historyContentReadGeneration = generation
                    confirmedHistoryEnd = nil
                    historyFresh = false
                    historyReadActivity = .idle
                    requestOutboxDispatch()
                    await syncIdleHistoryPage(generation: generation,
                                              preserveLoadedOlder: preserveLoadedOlder)
                    return
                }
                let page = try await api.readHistoryPage(sessionID: sessionID, before: nil)
                guard generation == revision, !Task.isCancelled, !suspended else { return }
                snap = try ChatSnapshot(page: page, run: run)
            } else {
                snap = try await readDeliveryEvidenceHead()
            }
            guard generation == revision, !Task.isCancelled else { return }
            self.recordRuntimeLog(.info, "history",
                "load ok messages=\(snap.messages.count) tools=\(snap.tools.count) active=\(snap.activeStreamID != nil)")
            try applySnapshot(snap, preserveLoadedOlder: preserveLoadedOlder)
            restoreRecoveryCheckpoint(from: snap)
            // 权威历史已经读到：之前的暂时性失败不再成立，停掉退避重试。
            historyLoadFailurePending = false
            // Do not erase the unresolved accepted-run status after history GET.
            if pendingSend == nil && !uncertain {
                notice = lastFinalizedOutcome == .completed ? nil : lastFinalizedOutcome?.notice
            }
            // 相位已由 applySnapshot 按 active_stream_id 落定；attach 会再确认一次。
            if case .active(let active) = snap.activeRunEvidence {
                if api.separatesRunAndHistory, let receipt = activeTurnRecovery,
                   receipt.runID != active { return }
                if reapedTransportRunID == active ||
                    (activeTurnRecovery?.runID == active && activeTurnRecovery?.terminalStatus != nil) {
                    // A：服务端仍报这个 Run 存活。
                    observedRun.observe(.active(runID: active))
                    pauseQueueForRecovery()
                    await settleReapedRunTransport(active: active, generation: generation)
                } else {
                    attach(streamID:active)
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
                    // 错误本身仍然要暴露：网络不可用正是用户该看到的信息。
                    self.error = error.localizedDescription
                    // 读不到历史本身不是 Run 事实。但「这一轮到底结束了没有」
                    // 取决于本地有没有已结算的证据：
                    //   已结算 → 确定结束，失败只是历史没读到（D，不影响发送）
                    //   否则   → 连「服务端有没有 Run 在跑」都答不上来（A），
                    //            当成 D 处理就会在真有一轮在跑时放行重发。
                    preserveExecutionOnHistoryFailure(independentRunEvidence)
                    if let savedAt = cachedHistoryDate {
                        historyReadActivity = .cached(savedAt: savedAt, syncing: false)
                    } else {
                        historyReadActivity = .idle
                    }
                    notice = pendingSend != nil
                        ? "上一条消息尚未确认送达，新消息会先保存在本机。"
                        : "网络暂时不可用，正在自动重试。"
                    // 有未决 POST 时，补读归核对流程（`reconcilePending`）所有，
                    // 这里不能再排一个 GET 去和它抢。
                    historyLoadFailurePending = true
                    scheduleAutomaticReconciliation()
                } else {
                    historyLoadFailurePending = false
                    self.error = error.localizedDescription
                    // 同 transient 分支：没有已结算证据时这是 A，不是 D。
                    preserveExecutionOnHistoryFailure(independentRunEvidence)
                    // 缓存失败保留 `.cached`（历史还在屏幕上），只是不再声称在核对。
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

    /// A content error cannot erase a separately observed active or
    /// unavailable Run. Without independent evidence, retain the conservative
    /// legacy recovery behavior. Never manufacture an idle state on error.
    private func preserveExecutionOnHistoryFailure(_ evidence: SessionRunEvidence?) {
        historyFresh = false
        if let evidence {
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
        if case .settled = observedRun { return }
        if activeTurnRecovery == nil, pendingSend == nil, !readOnly,
           !recoveryRecordsUnreadable, api.settledTerminalRunID(sessionID: sessionID) != nil { return }
        observedRun.observe(.unknown(runID: activeTurnRecovery?.runID))
    }

    func loadOlder() async {
        guard canLoadOlderHistory else { return }
        let generation = revision
        let requestedOffset = olderOffset
        loadingOlder = true
        defer { loadingOlder = false }
        do {
            // Browsing older messages is display work, not a Run probe.
            let snap = try await api.readHistoryPage(sessionID: sessionID, before: requestedOffset)
            guard generation == revision, olderOffset == requestedOffset,
                  !Task.isCancelled, !suspended else { return }
            guard snap.sessionID == sessionID else { throw ChatCoreError.malformed("history session mismatch") }
            // The content-only endpoint intentionally has no Run proof.
            // Accept only an adjacent older window; never consume its status.
            guard snap.rawMessageEndIndex == requestedOffset,
                  snap.olderOffset < requestedOffset else { return }
            if uncertain {
                guard unavailableRunStatusID != nil, canDisplayUnverifiedHistory else { return }
            }
            let oldIDs = Set(buffer.messages.map(\.id))
            let newMessages = snap.messages.filter { !oldIDs.contains($0.id) }
            let toolIDs = Set(buffer.tools.map(\.id))
            let newTools = snap.tools.filter { !toolIDs.contains($0.id) }
            // Accept or refuse the whole page before mutating anything. The old
            // order (prepend, then trim the oldest rows) removed the page that
            // had just arrived while `olderOffset` still moved past it, so the
            // range became unreachable and the cursor skipped history.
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
            // A dismissed page cancels its GET. Cancellation, suspension and
            // obsolete generation must not surface a spurious paging error
            // into a new/returned Session UI.
            guard generation == revision, !Task.isCancelled, !suspended else { return }
            if error is CancellationError { return }
            if handleAuthenticationFailure(error) { return }
            self.error = error.localizedDescription
            self.recordRuntimeLog(.error, "paging", "page fail category=\(Self.runtimeErrorCategory(error))")
        }
    }

    /// Bytes currently held by the data window; pages are budgeted against this.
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

    /// Drops the oldest rows only when the window grows past the budget through
    /// snapshot replacement (server window), never after an accepted page.
    /// 把消息窗口压回上限，并同步丢弃锚点已不在窗口内的工具。
    ///
    /// 预算（`loadedBytes`）把工具算进去了，但裁剪以前只动 `messages`：
    /// 工具占的字节永远不释放，长会话里分页会被提前拒绝（提示「已到上限」
    /// 而消息数远没到）；同时锚点失效的工具在时间线里三个分支都不命中，
    /// 等于静默消失。两个问题同一个根因，一起修。
    @discardableResult
    private func trimLoadedMessages() -> Bool {
        let count = buffer.messages.count
        var remainingBytes = loadedBytes
        guard count > Self.maxLoadedMessages || remainingBytes > Self.maxLoadedBytes else { return false }

        // Account for the tools that disappear when their message anchor is
        // evicted. Count and byte limits must describe the SAME retained window;
        // a 60-row snapshot containing huge tool results can exceed 16 MiB.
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

        // A single current turn can own more tool output than the entire data
        // budget. Drop oldest complete tool records first, never truncate a
        // message or discard the last tool; full history remains on the server.
        var removedTools = 0
        remainingBytes = loadedBytes
        if remainingBytes > Self.maxLoadedBytes && buffer.tools.count > 1 {
            for tool in buffer.tools.dropLast() where remainingBytes > Self.maxLoadedBytes {
                remainingBytes -= Self.cost(tool)
                removedTools += 1
            }
            if removedTools > 0 { buffer.tools.removeFirst(removedTools) }
        }
        // One oversized message/tool is kept intact rather than presenting
        // clipped content as if it were a complete server response.
        return removedMessages > 0 || removedTools > 0
    }

    /// 只保留「无锚点」或「锚点仍在窗口内」的工具。
    /// 无锚点的是尾部流式工具，本来就挂在末尾，不随裁剪失效。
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

    /// 把「空正文 + 附件」的本地行换成服务端那一行的真实 ID。
    ///
    /// 只接受唯一命中：候选必须全部满足角色、窗口、非旧回声、正文一致、
    /// 附件覆盖；命中 0 条继续等下一份快照，命中 ≥2 条直接放弃（保持显示文字）。
    private func bindPlaceholderCandidates(in snap: ChatSnapshot) {
        guard !placeholderCandidates.isEmpty else { return }
        var remaining: [PlaceholderCandidate] = []
        for candidate in placeholderCandidates {
            guard let historyEnd = candidate.historyEnd,
                  snap.olderOffset <= historyEnd,
                  snap.rawMessageEndIndex >= historyEnd else {
                // 窗口还不足以判断：留到下一份快照，不猜。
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
                // 0 条：继续等；≥2 条：永久放弃这次绑定（不猜）。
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

    /// A verified Gateway terminal and durable independent reply archive are
    /// enough to retire this exact accepted transaction. No history proof is
    /// required. Legacy backends keep their existing reconciliation path.
    @discardableResult
    func finalizeArchivedRun(runID: String, outcome: RunTerminalStatus?,
                             history: ChatSnapshot? = nil,
                             output: String? = nil,
                             verifiedStop: Bool = false,
                             restoreAutomaticQueue: Bool = false,
                             userConfirmedEnded: Bool = false) -> Bool {
        guard api.carriesRunSubmissionIdentity, draftStore != nil,
              !runtimeRetired, !suspended, !submitting, stopping == verifiedStop,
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
            api.wasMissingRunReleased(sessionID: sessionID, runID: runID)) else { return false }
        if let history {
            guard history.sessionID == sessionID, !history.readOnly,
                  history.activeStreamID == nil,
                  history.unavailableRunID == nil || history.unavailableRunID == runID else { return false }
        }
        // Receipt retirement depends on exact terminal evidence. A cold
        // session may remain read-only until its own access check succeeds.
        if let pending = pendingSend {
            guard let receipt, pending.id == receipt.pendingSendID,
                  pending.submissionKey == receipt.submissionKey else { return false }
        }
        let archived: Bool
        if let receipt {
            archived = archiveTerminalRun(receipt, output: output, userConfirmedEnded: userConfirmedEnded)
        } else if let outcome {
            archived = archiveObservedTerminalRun(runID: runID, outcome: outcome, output: output)
        } else { archived = false }
        guard archived else {
            outboxStorageHealth = .degraded(reason: "run archive not saved")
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
        // The archive now owns local rows and tool evidence. Keep the base
        // accumulator canonical so the next Run cannot adopt old stream IDs.
        if let archived = archivedRunReplies.first(where: { $0.runID == runID }) {
            let ids = Set(archived.messages.map(\.id))
            let toolIDs = Set(archived.tools.map(\.id))
            buffer.messages.removeAll { $0.sourceIndex == nil && ids.contains($0.id) }
            buffer.tools.removeAll { toolIDs.contains($0.id) }
        }
        lastEventID = nil
        streamID = nil
        buffer.lastEventID = nil
        buffer.terminal = true
        unavailableRunStatusID = nil
        reapedTransportRunID = nil
        clearApproval()
        clearClarify()
        // The old pre-POST index cannot prove delivery of the next POST
        // while history is stale. Wait for a fresh read before using it.
        confirmedHistoryEnd = nil
        latestRecoverySnapshot = nil
        if history != nil { readOnly = false }
        if let outcome { observedRun.observe(.settled(runID: runID, outcome: outcome)) }
        else { observedRun = .none }
        submissionDisposition = pendingSend == nil ? .none : .acceptedUnretired
        outboxStorageHealth = recoveryRecordsUnreadable ? .degraded(reason: "recovery records unreadable") : .ok
        historyFresh = false
        reconciling = false
        historyReadActivity = .idle
        streamActivity = .detached
        // A normal, verified SSE completion preserves both pause flags.
        // Recovery/STOP cannot implicitly resume an existing queue.
        if !restoreAutomaticQueue || outcome != .completed || uncertain {
            pauseQueueForRecovery()
        }
        historyLoadFailurePending = false
        if outcome == .completed || userConfirmedEnded { error = nil }
        notice = userConfirmedEnded ? "已按你的确认恢复会话，旧消息未重发。"
            : (outcome == .completed ? nil : outcome?.notice)
        flush()
        scheduleArchiveBackfill()
        if receipt == nil {
            // The old observed Run is terminal, but another device may have
            // started a successor. Do not derive new POST authority from the
            // archived content; obtain a fresh independent Run observation.
            awaitingObservedSuccessorOf = runID
            observedRun = .unknown(runID: nil)
            pauseQueueForRecovery()
            scheduleAutomaticReconciliation(immediate: true)
        } else if queuedTurns.first?.delivery == .accepted ||
            (outcome == .completed && !verifiedStop && !userConfirmedEnded && !restoreAutomaticQueue) {
            requestOutboxDispatch()
        }
        recordRuntimeLog(.info, "run-settlement", "outcome=\(outcome?.rawValue ?? "user-confirmed") run=\(observedRun.label) pending=\(submissionDisposition.label) store=\(outboxStorageHealth.label) historyFresh=\(historyFresh)")
        return receipt == nil || !uncertain
    }

    func finalizeVerifiedRun(_ snap: ChatSnapshot, runID: String,
                             outcome: RunTerminalStatus,
                             proofPages: [ChatSnapshot]? = nil,
                             historyWalk: RecoveryHistoryWalk? = nil,
                             restoreAutomaticQueue: Bool = false) throws -> Bool {
        guard !runtimeRetired, !suspended,
              activeTurnRecovery?.runID == runID || activeTurnRecovery == nil else { return false }
        // Production uses the protected archive exclusively. A failed archive
        // write cannot be bypassed by settling against a history snapshot.
        if api.carriesRunSubmissionIdentity, draftStore != nil {
            return finalizeArchivedRun(runID: runID, outcome: outcome, history: snap,
                restoreAutomaticQueue: restoreAutomaticQueue)
        }
        let streamedReply = buffer.messages.contains { $0.role == "assistant" && $0.id.hasPrefix("streaming:") }
        let receipt = activeTurnRecovery
        let pages = proofPages ?? [snap]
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
            updateQueuePause()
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

    /// Display a server-owned history window while execution status is unknown.
    /// This never writes confirmedHistoryEnd, retires a receipt or grants
    /// sending permission. Preserve a contiguous older prefix when possible.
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
            // A changed overlapping row may be a rewrite or a stale response.
            // Keep the existing projection until ordinary authoritative sync.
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
        // Identical periodic GETs must not publish or budget the entire
        // timeline again. A changed usage counter is still visible.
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

    /// One canonical content projection shared by normal loading and the
    /// independent idle-history path. It never writes execution, controls,
    /// a pending POST or queue state.
    private func applyHistoryContent(_ snap: ChatSnapshot, preserveLoadedOlder: Bool)
        -> (messages: [ChatMessage], tools: [ChatTool]) {
        let wasCached = cachedHistoryDate != nil
        let previousOffset = olderOffset
        var windowTrimmed = false
        let (earlierMessages, earlierTools) = historyPrefix(for: snap, source: buffer, preserve: preserveLoadedOlder)
        // 终态通知行（失败/取消/打断/预算上限）不在服务端历史里，是流式收尾产生的。
        // 它们要作为「可回看的记录」留在对话里，直到下一轮 submit 用全新 ChatTranscript
        // 清空——所以任何 reset 都带回，而不是只在「这轮刚结束」那一次带（那会让一次
        // 普通刷新/回前台就把失败记录抹掉）。
        let carriedNotices = buffer.notices
        let keepsAccumulator = !wasCached && lastEventID != nil && snap.activeStreamID != nil
            && snap.activeStreamID == streamID && !buffer.terminal
        // A history GET has no event cursor. Keep the in-memory accumulator
        // when it still describes the same live stream, including seen IDs.
        if wasCached || lastEventID == nil || snap.activeStreamID == nil || snap.activeStreamID != streamID || buffer.terminal {
            cancelCheckpointEncoding()
            let previousUsage = wasCached ? nil : buffer.usage
            let wasTerminal = buffer.terminal
            buffer = ChatTranscript()
            buffer.notices = carriedNotices
            buffer.usage = previousUsage
            buffer.messages = earlierMessages + snap.messages
            // 先装配工具再裁剪：反过来会让 earlierTools 逃过锚点清理。
            buffer.tools = earlierTools + snap.tools
            windowTrimmed = trimLoadedMessages()
            // 终态后必须保持「已收尾」：清掉 lastEventID 又不标记 terminal，
            // 会让随后的 attach 用空游标全量重连，把已渲染正文重放成新消息。
            if wasTerminal { buffer.terminal = true }
            lastEventID = nil
        }
        buffer.usage = buffer.usage?.merging(snap.usage) ?? snap.usage
        olderOffset = !earlierMessages.isEmpty || keepsAccumulator ? min(previousOffset, snap.olderOffset) : snap.olderOffset
        if windowTrimmed, let first = buffer.messages.first?.sourceIndex {
            // Rows trimmed from a server window are no longer loaded. Keep
            // their range reachable instead of jumping the next page below it.
            olderOffset = max(olderOffset, first)
        }
        // A fresh authoritative window can be smaller than the refused one, so
        // the local budget may have room again.
        if buffer.messages.count < Self.maxLoadedMessages { olderLimitReached = false }
        readOnly = snap.readOnly
        sessionModel = snap.model
        sessionProvider = snap.modelProvider
        return (earlierMessages, earlierTools)
    }

    /// A content read is scoped by the existing lifecycle revision. A new
    /// POST invalidates this read, but its completion cannot revoke that POST.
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
            // Keep the last execution observation and all delivery receipts.
            // The content failure is neither an unknown Run nor a failed POST.
            historyFresh = false
            historyLoadFailurePending = HistoryLoadFailure.classify(error) == .transient
            recordRuntimeLog(.info, "history", "content-only read failed category=\(Self.runtimeErrorCategory(error))")
            notice = "历史暂未更新，仍可发送消息。"
        }
    }

    func applySnapshot(_ snap:ChatSnapshot, preserveLoadedOlder: Bool = false,
                       verifiedTerminalRunID: String? = nil) throws {
        guard snap.sessionID == sessionID else { throw ChatCoreError.malformed("history session mismatch") }
        if api.separatesRunAndHistory, let receipt = activeTurnRecovery,
           case .active(let other) = snap.activeRunEvidence, other != receipt.runID {
            // Another Run is not the owner of this local transaction or its
            // stream projection. Do not attach it or replace local evidence.
            pauseQueueForRecovery()
            notice = "服务端还有其他任务在执行，已保留原消息。"
            probeAcceptedRun(receipt)
            return
        }
        if snap.activeRunEvidence != .absent {
            acceptedHistoryWalk = nil
            pendingHistoryWalk = nil
        }
        // Accepted receipt is durable delivery proof, even if status is
        // missing. Only the exact transaction can retire its pending record.
        if let receipt = activeTurnRecovery, let pending = pendingSend, !submitting,
           receipt.pendingSendID == pending.id, receipt.submissionKey == pending.submissionKey {
            if settleAcceptedReceipt(receipt) {
                settleAcceptedAttachments(pending.attachments.map(\.path))
                if pending.queuedTurnID == nil { clearOriginalDraft(pending.composerText) }
            }
        }
        // A status GET failure is not authoritative absence. Preserve the
        // streamed accumulator, SSE cursor, request cards and send lock.
        //
        // Unless this session already settled: a Run that reached a validated
        // terminal status does not become unfinished again because a later
        // history read cannot see its bookkeeping (the server drops run status
        // an hour after the terminal state). Re-locking here is what made the
        // composer flip back to "syncing" right after a successful settle.
        let alreadySettled = verifiedTerminalRunID != nil ||
            (activeTurnRecovery == nil && pendingSend == nil &&
             api.settledTerminalRunID(sessionID: sessionID) != nil)
        if snap.activeRunEvidence == .unknown && !alreadySettled {
            latestRecoverySnapshot = nil
            // A：Run 的存活状态读不到（status GET 失败 / 404 / tombstone）。
            // 事实来自快照，语义是「有一个 Run，但确认不了死活」。
            observedRun.observe(.unknown(runID: snap.unavailableRunID))
            pauseQueueForRecovery()
            if let unavailable = snap.unavailableRunID {
                unavailableRunStatusID = unavailable
                automaticRecoveryQuiet = false
            }
            let message = unavailableRunStatusID == nil
                ? "回复状态暂时无法确认，已保留消息，不会重复发送。"
                : "这次任务的状态暂不可用，仍可查看消息；正在自动同步。"
            if notice != message { notice = message }
            // Canonical content is readable even if the run bookkeeping has
            // expired. Never infer completion from display-only history.
            if unavailableRunStatusID != nil || (buffer.messages.isEmpty && buffer.tools.isEmpty) {
                displayUnverifiedHistory(snap)
            }
            // History lookup failure cannot erase the accepted receipt. Probe
            // the exact Run independently, including after a run-status 404;
            // otherwise the status remains unknown forever on this screen.
            if let receipt = activeTurnRecovery, !submitting {
                probeAcceptedRun(receipt)
            }
            return
        }
        // Manual/foreground history refresh must respect the same accepted
        // Run receipt as terminal SSE finalization. A stale GET is not allowed
        // to erase a visibly streamed answer after a recovery retry timeout.
        let streamedAssistantPresent = buffer.messages.contains {
            $0.role == "assistant" && $0.id.hasPrefix("streaming:")
        }
        if verifiedTerminalRunID == nil && buffer.terminal && buffer.failure == nil && streamedAssistantPresent &&
           !ChatFinalHistoryGate.canReplace(
               snap, sessionID: sessionID, receipt: activeTurnRecovery,
               streamedAssistantPresent: true, expectedRunID: streamID) {
            // Valid partial head is evidence for a contiguous older-page walk.
            // Keep the visible streamed reply until the complete proof exists.
            if let receipt = activeTurnRecovery,
               streamID == nil || streamID == receipt.runID,
               snap.activeRunEvidence == .absent, !snap.readOnly,
               receipt.terminalStatus != nil ||
                 receipt.historyEnd.map({ snap.olderOffset > $0 }) == true {
                latestRecoverySnapshot = snap
                // D：正文已在屏上，只是历史窗口不够翻页。
                historyFresh = false
                readOnly = false
                pauseQueueForRecovery()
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
                    : "正在核对这次回复的完整历史。"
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
        removePendingApprovals(for: snap.activeStreamID)
        // clarify 同理：权威快照说这一轮已经不是那个 run 了，卡片就必须撤掉，
        // 否则会留一个发给已结束 run 的输入框。
        removePendingClarifies(for: snap.activeStreamID)
        // 权威历史已到达：D 由这一处清掉，A/B/C 各自的结论在下面按快照与本地
        // 事实重新具名（pending / receipt / 写盘），不再由同一个布尔互相覆盖。
        //
        // Execution evidence was obtained independently of the page.
        // Record known live Runs in the same gate as terminal/unknown facts;
        // the phase only describes transport and user-interface activity.
        historyFresh = true
        switch snap.activeRunEvidence {
        case .absent:
            if activeTurnRecovery?.terminalStatus == nil { observedRun.observe(.none) }
        case .active(let runID):
            observedRun.observe(.active(runID: runID))
        case .unknown:
            break
        }
        // 核对在途（`reconcilePending` 自己那次 GET）由 +Send 置的 `.reconciling`
        // 持有「窗口内禁止并发发送」，快照不能顺手清掉。
        if submissionDisposition != .reconciling {
            submissionDisposition = .none
        }
        // 写盘能力无法从 GET 推得；下一次写失败会重新降级，与旧实现同口径。
        // A GET never repairs a failed durable record. Clear degradation
        // only when no named record still needs a verified write.
        if localRecordIssues[.activeRun] == nil && localRecordIssues[.pendingSend] == nil &&
            localRecordIssues[.queuedTurns] == nil && !recoveryRecordsUnreadable {
            outboxStorageHealth = .ok
        }
        confirmedHistoryEnd = snap.rawMessageEndIndex
        bindPlaceholderCandidates(in: snap)
        if let pending = pendingSend, !submitting {
            switch pending.resolution(in: snap) {
            case .delivered:
                guard acknowledgeDeliveredQueuedTurn(matching: pending) else {
                    // B：历史已证实送达，但本地队列行删不掉——绝不可当成「没送到」。
                    submissionDisposition = .acceptedUnretired
                    pendingAbsent = false
                    pauseQueueForRecovery()
                    break
                }
                guard clearPendingSend(expectedID: pending.id) else {
                    // B：同上，已受理但本地凭据未退休。
                    submissionDisposition = .acceptedUnretired
                    break
                }
                buffer.messages.removeAll { $0.id == pending.id }
                settleAcceptedAttachments(pending.attachments.map(\.path))
                // A queue transaction does not own the composer draft.
                if pending.queuedTurnID == nil { clearOriginalDraft(pending.composerText) }
            case .absent, .failed:
                let provenAbsent = pending.resolution(in: snap) == .absent
                if provenAbsent && pending.hiddenFromTranscript == true {
                    // An explicitly dismissed placeholder can be retired only
                    // after authoritative proof of absence.
                    guard clearPendingSend(expectedID: pending.id) else {
                        // B：已受理但本地凭据未退休。
                        submissionDisposition = .acceptedUnretired
                        break
                    }
                    submissionDisposition = .absent
                    notice = nil
                    break
                }
                pendingAbsent = provenAbsent
                // B：.absent 可安全重发；.failed 表示投递结果未知。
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
        // A restored accepted turn is independent from PendingSend. Even if
        // the backend temporarily omits active_stream_id, do not turn an old
        // assistant answer into permission to send another POST.
        if let receipt = activeTurnRecovery, !submitting, verifiedTerminalRunID != receipt.runID {
            if snap.activeStreamID == receipt.runID {
                if receipt.terminalStatus != nil {
                    // A lagging history response cannot resurrect a proven terminal Run.
                    // D：终态已有，历史滞后——不据此改判 Run 的死活。
                    historyFresh = false
                    pauseQueueForRecovery()
                } else if settleAcceptedReceipt(receipt), pendingSend == nil {
                    // C：本地恢复记录可读性。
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
                // Terminal evidence survives a history window that omits
                // this Run. Only an unresolved receipt needs a new probe.
                if let outcome = receipt.terminalStatus {
                    observedRun.observe(.settled(runID: receipt.runID, outcome: outcome))
                } else {
                    observedRun.observe(.unknown(runID: receipt.runID))
                }
                pauseQueueForRecovery()
                notice = "暂时无法确认回复是否结束，已保留消息，不会重复发送。"
                probeAcceptedRun(receipt)
            }
        }
        if let controls = snap.gatewayPendingControls, let activeRunID = snap.activeStreamID {
            restorePendingControls(controls, runID: activeRunID)
        }
        authenticationReported = false
        // 收到权威快照即证明登录有效、且已脱离「只显示磁盘历史」的缓存态。
        // 相位落到与 `active_stream_id` 一致的终态：有活跃流就是流式（尚未收到帧），
        // 否则回到静止态。调用方（load/attach 的收尾）若需要别的相位会在之后覆盖。
        historyReadActivity = .idle
        streamActivity = snap.activeStreamID == nil ? .detached : .streaming(connected: false)
        var record = ChatHistoryRecord(snapshot: snap)
        if !earlierMessages.isEmpty {
            // Do not overwrite the disk cache into a record that holds only the
            // newest window: re-attach the preserved older messages so the next
            // cold start still shows the previously paged history and its
            // oldest fetched cursor and tool details.
            record.messages.insert(contentsOf: earlierMessages, at: 0)
            record.tools.insert(contentsOf: earlierTools, at: 0)
            record.olderOffset = olderOffset
        }
        confirmedHistory = record
        historyStore?.schedule(record)
        // A canonical history refresh may retire a display archive but never
        // use that archive to infer a Run's execution state.
        retireSynchronizedArchives(in: snap)
        if !archivedRunReplies.isEmpty { confirmedHistoryEnd = nil }
        flush()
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
            notice = "回复仍在进行，结束前暂不能发送。"
            return false
        }
        guard latest.activeStreamID == nil else {
            notice = "服务端还有后台任务在运行，暂不能通过历史确认本轮结束。"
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
            notice = "正在核对较长回复的历史，已保留本次进度。"
            recordRuntimeLog(.info, "recovery", "history walk retained progress")
            return false
        }
        guard walk.provesAccepted(receipt, requireReply: true,
            allowAdditionalUsers: permitsAdditionalUserTurns(latest, receipt: receipt)) else {
            notice = "尚无法确认原消息与回复是否匹配，暂不能发送。"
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
            let finalized = try finalizeVerifiedRun(current, runID: receipt.runID,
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

    /// 「还有没弄清的事，需要继续自动核对」。
    ///
    /// 拆开后这里必须显式带上 `historyFresh`：D 类不再阻止发送，但仍然欠一次
    /// 成功的权威 GET，否则历史永远追不上。旧实现用一个 `uncertain` 同时承担
    /// 「锁发送」和「要重试」两个职责，这正是问题来源。
    ///
    /// `historyReadAttempted` 是限定条件：从未读过历史的模型（预热的离屏实例）
    /// 不欠任何 GET，不该被这条拉起来轮询。
    var needsAutomaticReconciliation: Bool {
        uncertain || pendingSend != nil || activeTurnRecovery != nil
            || (!historyFresh && historyReadAttempted && archivedRunReplies.isEmpty)
    }

    /// Single foreground GET-only owner. Time controls rate, not safety.
    /// Immediate wake replaces a sleeping timer, never an in-flight GET.
    func scheduleAutomaticReconciliation(immediate: Bool = false) {
        guard !runtimeRetired else { return }
        if immediate || exhaustedUnavailableRunID != unavailableRunStatusID {
            exhaustedUnavailableRunID = nil
        }
        if let unavailable = unavailableRunStatusID, exhaustedUnavailableRunID == unavailable {
            return
        }
        // A manual authoritative refresh can establish absence while an older
        // automatic owner is asleep (or has not started yet). Release that
        // owner now; absence is an explicit user-choice boundary.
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
            var lastDeepHistoryEnd: Int?
            var lastDeepAttemptAt: UInt64?
            while !Task.isCancelled && self.automaticReconciliationTicket == ticket {
                let delay: UInt64 = immediate && attempt == 0 ? 0
                    : self.automaticReconciliationDelay(attempt: attempt, failures: failures)
                // Jitter only real-time intervals; short injected test delays
                // remain deterministic. Explicit wakeups are never delayed.
                // Do not wake before the Gateway's missing-status cooldown,
                // otherwise every other tick skips the actual exact-Run GET.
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
                    _ = await self.reconcilePending()
                } else if let active = self.reapedTransportRunID,
                          self.streamID == active, self.activeTurnRecovery?.runID == active,
                          self.activeTurnRecovery?.terminalStatus == nil,
                          self.unavailableRunStatusID == nil, attempt % 5 != 0 {
                    // The transport is gone but its exact Run is known. Most
                    // ticks are lightweight status GETs; refresh history
                    // periodically and always after verified completion.
                    // A lightweight status GET must not reuse a stale history
                    // snapshot as the current tick's deep-reconciliation proof.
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
                // A stable head can still gain readable older pages later.
                // Bound expensive crawls independently of the fast status GET.
                let now = DispatchTime.now().uptimeNanoseconds
                if self.activeTurnRecovery != nil && !self.running && self.error == nil,
                   let latest = self.latestRecoverySnapshot, latest.activeRunEvidence == .absent,
                   self.acceptedHistoryWalk.map({ !$0.complete && $0.matchesHead(latest) }) == true ||
                    lastDeepHistoryEnd != latest.rawMessageEndIndex ||
                    lastDeepAttemptAt.map({ now - $0 >= self.automaticDeepRecoveryRetryNanoseconds }) != false {
                    lastDeepHistoryEnd = latest.rawMessageEndIndex
                    lastDeepAttemptAt = now
                    _ = await self.reconcileLongAcceptedRun()
                }
                if self.running || !self.needsAutomaticReconciliation { return }
                if self.pendingAbsent && self.activeTurnRecovery == nil { return }
                // Only completed recovery passes reporting the same missing
                // status consume this budget. Neither a long live Run nor a
                // transport outage is mistaken for a missing execution record.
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

    /// A missing active_stream_id is not terminal evidence. Query the exact
    /// accepted run; only an explicit terminal result can settle it without a
    /// matching reply in history.
    func probeAcceptedRun(_ receipt: ActiveTurnRecovery) {
        // Suppress only an *in-flight* duplicate. A completed unknown probe
        // must not prevent a later foreground/refresh retry of the same Run.
        guard activeRunProbeRunID != receipt.runID || activeRunProbeTask == nil else { return }
        // applySnapshot runs while `load` still owns the loading/syncing phase.
        // The probe task starts only after the current MainActor job yields, and
        // a later load cancels it, so the in-progress snapshot is the correct
        // place to schedule the one bounded receipt check.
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
                    // 事实：这次 probe 拿到了「还在跑」的权威回答。
                    if self.reapedTransportRunID == receipt.runID {
                        self.lockDownRunStatus("任务仍在执行，结果将自动同步。",
                            because: .run(.active(runID: receipt.runID)))
                        return
                    }
                    self.streamID = receipt.runID
                    // Acceptance cannot resolve an unrelated pending transaction.
                    let settled = self.settleAcceptedReceipt(receipt)
                    self.observedRun.observe(.active(runID: receipt.runID))
                    if self.pendingSend == nil {
                        self.submissionDisposition = .none
                    } else {
                        self.submissionDisposition = self.pendingAbsent ? .absent : .awaitingDecision
                    }
                    if settled && !self.recoveryRecordsUnreadable {
                        self.outboxStorageHealth = .ok
                    } else {
                        self.outboxStorageHealth = .degraded(reason: settled
                            ? "recovery records unreadable" : "accepted receipt not settled")
                    }
                    self.attach(streamID: receipt.runID)
                    if !self.uncertain {
                        self.resumeQueueAfterRecovery()
                        self.notice = nil
                    } else { self.pauseQueueForRecovery() }
                case .terminal(let outcome):
                    guard !self.running, self.streamTask == nil,
                          self.streamID == nil || self.streamID == receipt.runID else { return }
                    // A：probe 拿到终态，Run 已结算（历史是否跟上另算）。
                    self.observedRun.observe(.settled(runID: receipt.runID, outcome: outcome))
                    // 事实：这次 probe 给出了服务端终态（刚发的 status GET，或此前
                    // 已记下的同一 Run 终态）；正文取服务端保存的最终回复，
                    // 历史是否已落盘是另一件事，由随后的 finalized 决定。
                    // A confirmed terminal status still requires a final read-only
                    // history GET; do not replay the original accepted POST.
                    self.pauseQueueForRecovery()
                    guard self.rememberTerminalStatus(runID: receipt.runID, outcome: outcome),
                          let terminalReceipt = self.activeTurnRecovery else {
                        // C：终态落不到本地记录。
                        self.outboxStorageHealth = .degraded(reason: "terminal status not recorded")
                        return
                    }
                    self.streamID = nil
                    if self.finalizeArchivedRun(runID: receipt.runID, outcome: outcome) { return }
                    do {
                        let finalHistory = try await self.readDeliveryEvidenceHead()
                        guard generation == self.revision, !Task.isCancelled, !self.suspended,
                              self.activeTurnRecovery == terminalReceipt else { return }
                        if self.finalizeArchivedRun(runID: receipt.runID, outcome: outcome, history: finalHistory) {
                            return
                        }
                        guard finalHistory.sessionID == self.sessionID,
                              finalHistory.activeRunEvidence == .absent, !finalHistory.readOnly else {
                            // D：终态已确认，缺的是历史内容 / 只读。
                            self.historyFresh = false
                            self.notice = "任务已结束，最后的回复尚未完整同步。"
                            return
                        }
                        _ = try self.finalizeVerifiedRun(finalHistory, runID: receipt.runID,
                            outcome: outcome)
                    } catch {
                        guard generation == self.revision, !Task.isCancelled,
                              self.activeTurnRecovery == terminalReceipt else { return }
                        if self.handleAuthenticationFailure(error) { return }
                        if self.finalizeArchivedRun(runID: receipt.runID, outcome: outcome) { return }
                        // D：终态已确认，只是这次历史 GET 失败。
                        self.historyFresh = false
                        self.notice = "任务已结束，但最后的回复同步失败，请稍后重试。"
                    }
                case .unresolved:
                    // Bounded exact-Run 404 proof retires the local live
                    // indicator, not the accepted POST receipt. Discard any
                    // retired SSE callback without touching a newer stream.
                    guard self.streamID == nil || self.streamID == receipt.runID else { return }
                    self.unavailableRunStatusID = receipt.runID
                    self.automaticRecoveryQuiet = false
                    // A：404/410/tombstone，服务端拿不到这个 Run 的状态。
                    self.observedRun.observe(.unknown(runID: receipt.runID))
                    self.pauseQueueForRecovery()
                    // Do not invalidate a concurrent read-only page on each
                    // repeated 404 when no stream remains to retire.
                    if self.streamID != nil || self.streamTask != nil || self.running {
                        self.revision &+= 1
                        self.streamTask?.cancel()
                        self.streamTask = nil
                        self.streamID = nil
                    }
                    self.streamActivity = .detached
                    self.notice = "这次任务的状态暂不可用，仍可查看消息；正在自动同步。"
                case .unknown:
                    // A：status 落不到本地，Run 死活未知。
                    self.observedRun.observe(.unknown(runID: receipt.runID))
                    self.pauseQueueForRecovery()
                    self.notice = "暂时无法确认回复是否结束，已保留消息，不会重复发送。"
                }
            } catch {
                guard generation == self.revision, !Task.isCancelled,
                      self.activeTurnRecovery == receipt else { return }
                if self.handleAuthenticationFailure(error) { return }
                // A：状态同步失败 ≠ 历史不新。
                self.observedRun.observe(.unknown(runID: receipt.runID))
                self.pauseQueueForRecovery()
                self.notice = "回复状态同步失败，请稍后重试，不会重复发送。"
            }
        }
    }

    /// One display-only backfill owner. No phase change, Run probe, POST,
    /// queue mutation or receipt retirement; users can send while GET waits.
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
            // This foreground owner is bounded. Ambiguous legacy records
            // remain durable; opening/refreshing the session retries them.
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
                    // Boundary-free archives may still be identified by an
                    // exact tool call in older history. Do not stop lookback
                    // merely because the original boundary was unavailable.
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
                    // A late/rewritten window must not erase newer content.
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
                    // Content failure does not turn a settled Run into unknown.
                    if self.handleAuthenticationFailure(error) { return }
                }
                attempt += 1
            }
        }
    }

    func flush() {
        publishTask?.cancel()
        publishTask = nil
        transcript = conversationStore.presentation
        reasoning = buffer.reasoning
        scheduleArchiveBackfill()
    }

    private func schedulePublication(generation:UInt) {
        guard publishTask == nil else { return }
        publishTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds:40_000_000) }
            catch { return }
            guard let self, generation == self.revision, !Task.isCancelled else { return }
            self.flush()
        }
    }


    /// - Parameter recoverBudget: 断线后重新订阅的剩余次数。
    ///   服务端可能报着 `activeStreamID` 却一帧也推不出来（run 已死但终态没落盘）。
    ///   每重入一次减一，耗尽就落定成待核对态，把决定权交回用户，
    ///   而不是让界面永远停在「正在恢复」。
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
                    // 收尾时「已连上」这一位必然失效：流已经断了。
                    if self.streamActivity != .detached && !self.stopping {
                        self.streamActivity = .streaming(connected: false)
                    }
                    self.reconciling = false
                    // Arm read-only recovery after releasing stream ownership.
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
                        // A late frame belongs to the exact run and immutable
                        // model instance that installed this stream handler.
                        // Generation alone cannot identify a resubscribed run.
                        guard self.accepts(self.runContext(for: active, generation: generation)),
                              !Task.isCancelled else { return true }
                        if !self.streamConnected {
                            self.recordRuntimeLog(.info, "stream", "connected stream=\(active) resumed=\(self.lastEventID != nil)")
                        }
                        // 收到帧即「已连上」。若此前处于重连中，这一帧就结束了恢复期，
                        // 恢复提示与残留错误一并撤掉。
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
                        // 事实：这一帧已经解析，并且带着服务端给的游标（可续传位置）。
                        if frame.event == "replay_truncated" {
                            // The gateway's replay window expired while the
                            // accepted Run may still be live (possibly waiting
                            // for user approval). Never settle it as a failure,
                            // discard actionable cards, or send queued turns.
                            // A stale Last-Event-ID would trigger the same gap
                            // on the next reconnect; start the next read-only
                            // recovery from the newest authoritative state.
                            self.cancelCheckpointEncoding()
                            self.lastEventID = nil
                            self.buffer.lastEventID = nil
                            _ = self.draftStore?.saveCheckpoint(nil)
                            // A：重放窗口过期，Run 可能仍在跑。
                            self.observedRun.observe(.unknown(runID: self.streamID ?? active))
                            self.pauseQueueForRecovery()
                            self.notice = "连接无法继续，已保留消息与待处理请求，暂不能发送。"
                        }
                        if frame.event == "approval" {
                            // run 挂在服务端等这一票。能认出请求就出卡片；
                            // 认不出（老版本后端只给一句话）退回文字提示，别出空卡片。
                            let runID = self.streamID ?? active
                            if let pending = ChatPendingApproval.make(from: frame, runID: runID) {
                                let isNew = self.upsertPendingApproval(pending)
                                self.notice = nil
                                // 只在请求身份首次出现时提醒一次；
                                // 同一请求重复推送不该重复打扰。
                                if isNew {
                                    self.onApprovalArrived?(self.sessionID, pending.requestID)
                                }
                            } else {
                                self.notice = "这次审批暂不能在 App 内处理，可在网页版继续。"
                            }
                        } else if frame.event == "approval_resolved" {
                            if let resolved = (try? JSONSerialization.jsonObject(with: Data(frame.data.utf8))) as? [String: Any],
                               let requestID = resolved["request_id"] as? String {
                                let runID = self.streamID ?? active
                                self.removePendingApproval(requestID: requestID, runID: runID,
                                    generation: resolved["execution_generation"] as? Int)
                            }
                        } else if frame.event == "clarify" {
                            // agent 卡在这儿等服务端拿到答复。以前只写一句
                            // 「请在 WebUI 处理后刷新」——纯网关实例根本没有 WebUI
                            // 可去，任务会一直挂到超时。现在出可操作卡片。
                            let runID = self.streamID ?? active
                            if let pending = ChatPendingClarify.make(from: frame, runID: runID) {
                                let isNew = self.upsertPendingClarify(pending)
                                self.notice = nil
                                // 与审批同一规则：只在身份首次出现时提醒一次。
                                if isNew {
                                    self.onClarifyArrived?(self.sessionID, pending.requestID)
                                }
                            } else {
                                // 解析不出 request_id / execution_generation 就没法答复，
                                // 与其留一张点了会 400 的卡片，不如明说去哪儿处理。
                                self.notice = "这次补充信息暂不能在 App 内填写，可在网页版继续。"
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
                                    // Persist the terminal-only reply before the stream
                                    // is detached. GET may already have expired.
                                    if self.api.carriesRunSubmissionIdentity,
                                       self.draftStore != nil, let receipt = self.activeTurnRecovery,
                                       !self.archiveTerminalRun(receipt, output: terminalOutput) {
                                        self.outboxStorageHealth = .degraded(reason: "run archive not saved")
                                    }
                                    // A：SSE 终态是 Run 的权威结局。
                                    self.observedRun.observe(.settled(runID: active, outcome: outcome))
                                    if self.api.carriesRunSubmissionIdentity, self.draftStore != nil,
                                       self.activeTurnRecovery == nil, self.pendingSend == nil,
                                       !self.archiveObservedTerminalRun(runID: active, outcome: outcome, output: terminalOutput) {
                                        self.outboxStorageHealth = .degraded(reason: "observed run archive not saved")
                                    }
                                }
                                self.clearApproval()
                            }
                            let failure = self.buffer.failure
                            self.recordRuntimeLog(
                                failure == nil ? .info : .error, "stream",
                                "terminal outcome=\(terminalOutcome?.rawValue ?? "unverified") failure=\(failure != nil)")
                            self.flush()
                            // A concurrent STOP owns terminal authorization.
                            // Even an SSE done frame cannot unlock sending or
                            // flush the queue until that exact run is verified.
                            if self.stopping {
                                self.notice = "正在确认回复是否已停止，并同步最后的消息。"
                                return true
                            }
                            // 终态已到：本轮结束。核对标志与相位正交，单独置起。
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
                        // 事实：订阅已被服务端回收（404/410），SSE 这条通道没了。
                        await settleReapedRunTransport(active: active, generation: generation)
                        return
                    }
                    self.recordRuntimeLog(.warning, "stream", "interrupted category=\(Self.runtimeErrorCategory(error))")
                    self.error = error.localizedDescription
                }
                guard generation == revision, !Task.isCancelled else { return }
                if buffer.terminal {
                    if stopping {
                        // The STOP POST might still be in flight. Its callback
                        // will verify the run; do not settle via the ordinary
                        // stream-completion path or auto-dispatch a queued turn.
                        if stopAcknowledged {
                            await verifyPendingStop()
                            if stopping { scheduleStopStatusPolling() }
                        }
                        return
                    }
                    guard let outcome = terminalOutcome, terminalEvidenceSaved else {
                        // EOF, malformed status and generic stream errors cannot
                        // retire the accepted receipt or dispatch the queue.
                        await settleReapedRunTransport(active: active, generation: generation)
                        return
                    }
                    let terminalFailure = buffer.failure
                    // Native Gateway: the protected archive is the handoff,
                    // not a final history GET. Preserve normal queue intent.
                    if api.carriesRunSubmissionIdentity, draftStore != nil,
                       (activeTurnRecovery?.runID == active ||
                        (activeTurnRecovery == nil && pendingSend == nil)) {
                        if finalizeArchivedRun(runID: active, outcome: outcome,
                            output: terminalOutput, restoreAutomaticQueue: true) {
                            error = terminalFailure
                            if outcome == .completed {
                                completedReplies &+= 1
                                pendingSlashCommand = nil
                                if !observedRun.isUnknown {
                                    await flushQueuedIfNeeded(completedStreamID: active)
                                }
                            }
                        } else {
                            reconciling = false
                            streamActivity = .detached
                            pauseQueueForRecovery()
                            scheduleAutomaticReconciliation()
                        }
                        return
                    }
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
                                if finalizeArchivedRun(runID: active, outcome: outcome, history: snap) { return }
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
                        let finalized = try finalizeVerifiedRun(snap, runID: active,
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
                        if finalizeArchivedRun(runID: active, outcome: outcome) { return }
                        self.error = error.localizedDescription
                        // 核对失败：本轮结局仍无证据，退回静止态。
                        // D：只说明这次历史没读到，不据此改判 Run 的死活。
                        streamActivity = .detached
                        // D：收尾的那次历史 GET 失败。
                        historyFresh = false
                        notice = "消息同步失败，暂不能发送，请稍后重试。"
                    }
                    let decision = ChatRuntimeCoordinator.terminalAction(
                        stopPending: stopping || stopAcknowledged,
                        sameRun: activeTurnRecovery == nil,
                        terminalFrame: terminalOutcome != nil,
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
                        } else if terminalOutcome == nil {
                            // 连终态证据都没有：Run 结局未知。
                            observedRun.observe(.unknown(runID: active))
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
                    return
                }
                // A stop acknowledgement keeps the sending lock even if SSE
                // disconnects; status verification owns its terminal decision.
                if stopping {
                    notice = "已请求停止，但连接中断，正在确认回复状态。"
                    return
                }
                // EOF and transport errors both recover via GET only. The
                // budget is per attachment, not reset by a successful token.
                //
                // 事实：SSE 已经推不出东西了（EOF / 传输错误 / 空转），
                // 这一轮只能靠 GET 核对。事件只说这个事实，怎么重试由旧逻辑照旧决定。
                var recovered = false
                while retries < 3 && !recovered {
                    retries += 1
                    self.recordRuntimeLog(.info, "stream", "recover attempt=\(retries)")
                    // 重连期间本轮**未结束**：相位是 `.reconnecting`，
                    // `isRunning` 为真，但 `allowsSteer` 为假（服务端此刻没有
                    // 活跃 agent 可注入）。这是本版修掉的真实缺陷。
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
                            // The new-turn receipt was verified and removed by
                            // applySnapshot. Its history boundary is now nil;
                            // do not incorrectly fall through to "unconfirmed".
                            notice = nil
                            streamActivity = .detached
                            return
                        }
                        if let next = snap.activeStreamID {
                            // 服务端确认这一轮还活着：更新目标流、让外层循环重新订阅。
                            //
                            // 原实现只写 `recovered = true` 就退出内层重试循环，
                            // 外层 `while` 随即结束、函数返回、`streamTask` 在 defer 里
                            // 被清空——**之后再没有任何人订阅这条流**。表现就是提示停在
                            // 「连接中断，正在恢复后台状态」，服务端仍在推帧、客户端一帧
                            // 收不到，用户只能自己去刷新。
                            //
                            // 这里改成更新 `active` 并重置重试预算，然后 `continue`
                            // 让外层循环用新 id 重新 `streamNativeTurn`（从 `lastEventID`
                            // 续传）。不能调 `attach`：那会新建 streamTask 并推进 revision，
                            // 让当前这个循环的收尾逻辑全部失效。
                            active = next
                            // 不重置 `retries`：GET 预算是整轮共享的，
                            // 重订阅只换目标流，不该凭空多给三次核对机会。
                            recovered = true
                            self.recordRuntimeLog(.info, "stream", "recovered stream=\(next)")
                            // 只重订阅一次。
                            //
                            // 服务端可能一直报着 active 却一帧都推不出来（run 已死、
                            // 终态没落盘）。若允许无限重订阅，外层 while 会「重新 stream →
                            // 立刻 EOF → 再 GET → 再重订阅」死循环，界面永远停在
                            // 「正在恢复」，用户永远等不到结果。
                            //
                            // 一次足够：真活着的流重订后必然有帧进来（那帧会清掉
                            // 恢复提示并让循环正常推进）；一帧都没有就说明这个 id 是死的，
                            // 交给下面的耗尽分支落定成待核对态。
                            // 重订阅本身不消耗 GET 预算：`retries` 只统计「确认存活」
                            // 的尝试次数。上限用 `resubscribed` 单独计，与 GET 预算正交，
                            // 这样「服务端报 active 但推不出帧」最终会收敛，而不是无限循环。
                            resubscribed += 1
                            guard resubscribed <= 3 else {
                                self.recordRuntimeLog(.error, "stream",
                                    "resubscribe gave no frames stream=\(next)")
                                streamActivity = .detached
                                // A：报着 active 却一帧也没有，Run 死活未知。
                                observedRun.observe(.unknown(runID: active))
                                notice = "网络不稳定，暂时无法确认回复是否结束。请同步状态，不会重复发送。"
                                return
                            }
                            break
                        } else {
                            // P0：没有 active stream 不等于「这轮已完成」。
                            //
                            // 服务端可能仍在跑，只是这次 GET 没返回活跃 id（写盘/路由
                            // 的瞬时不一致，或 run 刚结束但终态还没落到历史里）。原来这里
                            // 直接 `streamActivity = .detached` 并返回，绕过完成计数与队列 flush
                            // 判定：一旦误判，`canSend` 变真，排队的那条会被自动发出，
                            // 造成两个轮次并发。
                            //
                            // 恢复路径手里没有 `done`/`stream_end` 帧，所以必须由快照
                            // 自己证实「上一轮确实结束了」。证实不了就停在待核对态，
                            // 不自动续发——宁可让用户点一下，也不要静默重复执行。
                            if !uncertain && activeTurnRecovery == nil && snap.confirmsRunFinished(afterRawIndex: activeTurnHistoryBoundary) {
                                error = nil
                                notice = nil
                                streamActivity = .detached
                                return
                            }
                            error = nil
                            notice = "连接已恢复，上一条回复状态尚未确认，已暂停队列。"
                            streamActivity = .detached
                            // A：上一轮是否结束没有证据。
                            observedRun.observe(.unknown(runID: active))
                            return
                        }
                    } catch {
                        guard generation == revision, !Task.isCancelled else { return }
                        if handleAuthenticationFailure(error) { return }
                        self.error = error.localizedDescription
                    }
                }
                if !recovered {
                    self.recordRuntimeLog(.error, "stream", "recover exhausted retries=\(retries)")
                    // 预算耗尽：本轮仍未确认结束，退回静止态并锁住发送。
                    streamActivity = .detached
                    // A：预算耗尽，Run 结局仍未确认。
                    observedRun.observe(.unknown(runID: active))
                    // 文案只说用户能做的事。
                    //
                    // 原文案是「自动恢复已达上限，请刷新核对后台状态；不会自动重发消息」——
                    // 「后台状态」对用户不是可操作的概念（他看不到服务端在跑什么），
                    // 「刷新」也不是这里的动作（重连是自动的）。真正要表达的是：
                    // 连接断过、这一轮到底结束没有不确定、点一下核对就能确认、不会重复执行。
                    notice = "连接中断后，暂时无法确认回复是否结束。请同步状态，不会重复发送。"
                    return
                }
            }
        }
        // Messages admitted while the initial POST was awaiting its receipt
        // (or while disconnected) must not need another tap to reach FIFO.
        // The dispatcher still checks the exact Run, pause, receipt and
        // authenticated canonical capabilities before any network mutation.
        requestOutboxDispatch()
    }


    /// 一条 run 的 SSE transport 已被服务端回收（订阅返回 404/410）。
    ///
    /// 服务端两个保留期不对称（`api_server.py`）：
    /// `_RUN_STREAM_TTL = 300`（SSE 缓冲，从 run 创建起算）与
    /// `_RUN_STATUS_TTL = 3600`（终态 status 供轮询）。于是存在近一小时的窗口：
    /// status 与 history 仍报 `active_stream_id`，但订阅 events 必然 404。
    ///
    /// 这正是「长回答执行很久之后卡住」的机制——回合越长，越容易在掉线跨过那
    /// 5 分钟。客户端若把它当成重连失败去重试订阅，就一直撞同一堵墙，
    /// 界面停在「连接中断，正在恢复后台状态」并挂着 HTTP 404。
    ///
    /// 这里改用仍然保留的 status 落定：**不重试订阅、不重发消息**。
    ///
    /// 单独成函数而不是写在 `catch` 闭包里：把这段 switch 放进闭包会让
    /// Swift 6.4.2 的 `-swift-version 5` 类型检查器内部断言崩溃
    /// （`TypeCheckDecl.cpp:2766`），那是编译器缺陷，但拆分后即可绕开。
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
                // status 说还在跑，但实时连接已经没了：再也收不到帧。
                // 不重试订阅，也不假装结束，把决定权交给用户。
                // 事实：probe 明确报「还在跑」。
                lockDownRunStatus("任务仍在执行，结果将自动同步。",
                                  because: .run(.active(runID: active)))
            case .terminal(let outcome):
                // Preserve exact terminal proof before the fallible final GET.
                guard rememberTerminalStatus(runID: active, outcome: outcome) else {
                    lockDownRunStatus(unconfirmed,
                        because: .storeDegraded(reason: "terminal status not recorded"))
                    return
                }
                // A：status 已给终态，Run 结算完成；随后的 final GET 只影响历史新鲜度。
                observedRun.observe(.settled(runID: active, outcome: outcome))
                // 事实：GET /v1/runs/{id} 报了终态（正文用服务端记下的最终回复，
                // 与历史是否已落盘无关）。
                if finalizeArchivedRun(runID: active, outcome: outcome) { return }
                let snap = try await readDeliveryEvidenceHead()
                guard accepts(runContext(for: active, generation: generation)), !Task.isCancelled else { return }
                if finalizeArchivedRun(runID: active, outcome: outcome, history: snap) { return }
                guard !stopping, snap.sessionID == sessionID, !snap.readOnly,
                      snap.activeRunEvidence == .absent else {
                    lockDownRunStatus(unconfirmed, because: .historyPending)
                    return
                }
                if try finalizeVerifiedRun(snap, runID: active, outcome: outcome) {
                    self.error = nil
                    streamActivity = .detached
                } else {
                    lockDownRunStatus("最终内容仍在同步，确认前不会重新发送。",
                                      because: .historyPending)
                }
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
            if let receipt = activeTurnRecovery, receipt.runID == active,
               let outcome = receipt.terminalStatus,
               finalizeArchivedRun(runID: active, outcome: outcome) { return }
            self.error = error.localizedDescription
            lockDownRunStatus(unconfirmed, because: .run(.unknown(runID: active)))
        }
    }

    /// 落定成「静止 + 待核对」：发送保持锁定，不做任何自动重发。
    ///
    /// 锁的原因必须由调用方具名给出（`RunStatusLockdown`）：A 类写 `observedRun`，
    /// C 类写 `outboxStorageHealth`，D 类只写 `historyFresh`。以前它无条件写成
    /// 「Run 状态未知」，于是「最终内容还在同步」这种纯历史原因也会长出一把
    /// Run 锁——这是 `uncertain` 混装四类事实最集中的一处。
    private func lockDownRunStatus(_ message: String, because fact: RunStatusLockdown) {
        guard !stopping else { return }
        streamActivity = .detached
        switch fact {
        case .run(let state):
            observedRun.observe(state)
        case .storeDegraded(let reason):
            outboxStorageHealth = .degraded(reason: reason)
        case .historyPending:
            historyFresh = false
        }
        pauseQueueForRecovery()
        notice = message
        scheduleAutomaticReconciliation()
    }

    func resumeForeground() async {
        guard !runtimeRetired else { return }
        // STOP remains STOP across background transitions. Only a read-only
        // run probe may resolve it; a general refresh would erase its phase.
        if stopping {
            suspended = false
            await verifyPendingStop()
            if stopping { scheduleStopStatusPolling() }
            return
        }
        // 前台已有流连接就不打断它；后台断开后仅 GET 恢复，绝不重发。
        if streamTask != nil { return }
        await refresh(silent: !transcript.messages.isEmpty, preserveLoadedOlder: true)
        noteRunRecoveryState()
        scheduleAutomaticReconciliation(immediate: true)
    }

    /// Only the pending reconciliation owner may refresh while holding the
    /// reconciliation lock. An ordinary refresh cannot revoke that ownership.
    func refresh(silent: Bool = false, preserveLoadedOlder: Bool = false,
                 resetReconciling: Bool = true) async {
        guard !runtimeRetired, !resetReconciling || !reconciling,
              historyContentReadGeneration != revision else { return }
        cancelArchiveBackfill()
        if stopping {
            // A manual status check must not convert STOP into an ordinary
            // history load or accidentally reopen ordinary sending.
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
        outboxAttachmentUploadTask?.cancel()
        cancelArchiveBackfill()
        persistRecoveryCheckpoint(force: true)
        automaticReconciliationTask?.cancel()
        automaticReconciliationTask = nil
        automaticReconciliationTicket = nil
        automaticReconciliationWaiting = false
        automaticRecoveryQuiet = false
        suspended = true
        flush()
        if let historyStore { Task { await historyStore.flush() } }
        resumeRequested = false
        publishTask?.cancel()
        publishTask = nil
        activeRunProbeTask?.cancel()
        activeRunProbeTask = nil
        activeRunProbeRunID = nil
        activeRunProbeTicket = nil
        revision &+= 1
        streamTask?.cancel()
        streamTask = nil
        stopStatusPollTask?.cancel()
        stopStatusPollTask = nil
        stopStatusPollTicket = nil
        // 离开会话页：连接暂停。`suspended` 是与相位正交的独立事实，表达
        // 「这台设备不再接收帧」；相位按「这一步在等什么」分别落定：
        //
        // - `.submitting` / `.stopping`：**原样保留**。它们等的是 POST 响应和服务端
        //   确认，与收不收帧无关。清掉 `.submitting` 会让 `load()` 里那条
        //   `if submitting { resumeRequested = true; return }` 失效——重进页面时
        //   会并发发起第二个 GET，而 POST 一落地又补一次，两个请求互相推进
        //   revision，最终谁的历史都留不下来。
        // - `.streaming` / `.reconnecting`：保留 running，只撤「已连上」。
        //   服务端那一轮并没有因为本机离开页面就结束。
        // - `.loading` / `.syncing`：必须回到 `.idle`。上面已经推进了 revision，
        //   被取消的在途 GET 不会再回来收尾（它的 defer 因 generation 失配跳过），
        //   相位就会永久卡在 `.loading`，后续 refresh 的 `guard !loading, !syncing`
        //   会把所有请求挡在门外。
        // - `.cached`：保留。磁盘历史还在屏幕上，`applySnapshot` 靠它判断
        //   要丢弃过期的 model/usage 元数据。
        // Cancelling a history request does not clear a POST or STOP.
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

/// Every terminal handler and queued dispatch uses this one policy. STOP has
/// priority over an in-flight SSE terminal, and a verified reply cannot reset
/// a separately persisted user pause or a recovery safety pause.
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
