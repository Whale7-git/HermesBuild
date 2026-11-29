import Foundation

/// 相位收敛后的回归网。
///
/// 这一组测试的目的不是「测 UI」，而是把原先散在 18 个布尔里的组合规则钉死成
/// 可执行断言。三个谓词（canSend / canSendWhileRunning / canResendPending）原先
/// 各写一遍否定条件，条数还不一样——这里用穷举把所有相位与正交事实的乘积跑一遍，
/// 任何一处漂移都会立刻失败。
extension ModelTests {
    @MainActor static func phaseTransitionTests() async throws {
        var checks = 0
        func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
            checks += 1; precondition(condition(), label)
        }

        // MARK: 相位互斥：一次只有一个

        expect(ChatPhase.idle.isRunning == false && ChatPhase.idle.isLoading == false
               && ChatPhase.idle.isSyncing == false && ChatPhase.idle.isConnected == false,
               "idle is the only fully static phase")

        expect(ChatPhase.loading.isLoading && !ChatPhase.loading.isRunning,
               "loading is not running: the first frame has not arrived yet")
        expect(ChatPhase.syncing.isSyncing && !ChatPhase.syncing.isRunning,
               "silent sync keeps the conversation visible and is not running")
        expect(ChatPhase.submitting.isRunning && !ChatPhase.submitting.isConnected,
               "submitting is running but has no stream yet")
        expect(ChatPhase.stopping.isRunning, "stopping is still part of the same turn")
        expect(ChatPhase.reconnecting.isRunning && !ChatPhase.reconnecting.isConnected,
               "reconnecting is running: the server turn did not end, only the socket did")
        expect(ChatPhase.streaming(connected: false).isRunning
               && !ChatPhase.streaming(connected: false).isConnected,
               "streaming before the first frame is running but not connected")
        expect(ChatPhase.streaming(connected: true).isConnected,
               "streaming after a frame is connected")
        expect(ChatPhase.needsLogin.isRunning == false && ChatPhase.needsLogin.isConnected == false,
               "an expired session owns no stream")

        // 磁盘缓存：只读、非运行、可带 syncing 位
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        let cachedIdle = ChatPhase.cached(savedAt: stamp, syncing: false)
        let cachedBusy = ChatPhase.cached(savedAt: stamp, syncing: true)
        expect(cachedIdle.isCached && !cachedIdle.isRunning && !cachedIdle.isSyncing,
               "cached without a network round trip is not syncing")
        expect(cachedBusy.isSyncing, "cached while verifying the network reports syncing")
        expect(cachedIdle.cachedSince == stamp && ChatPhase.idle.cachedSince == nil,
               "only the cached phase carries a disk timestamp")

        // Verify the actual production model rather than a second
        // independently constructed set of state/policy facts.
        let policy = NativeChatModel(sessionID: "policy", api: PhaseOnlyService())
        policy.readOnly = false
        for phase in allPhases() {
            policy.phase = phase
            expect(policy.canAcceptMessage, "local admission remains available in \(phase)")
            expect(policy.canSend == (phase == .idle),
                   "legacy HTTP dispatch needs an idle authorized session, got \(phase)")
            let steering: Bool
            if case .streaming = phase { steering = true } else { steering = false }
            expect(policy.canSendWhileRunning == steering, "steering follows actual stream ownership")
            expect(!policy.canResendPending, "no pending receipt means no resend")
        }

        let blockers: [(String, (NativeChatModel, Bool) -> Void)] = [
            ("readOnly", { $0.readOnly = $1 }),
            ("uncertain", { model, blocked in
                if blocked { model.gate.observeRun(.unknown(runID: "unknown")) }
                else { model.gate.resetRunForNewTransaction() }
            }),
            ("suspended", { $0.suspended = $1 }),
            ("reconciling", { $0.reconciling = $1 }),
            ("sendingWhileRunning", { $0.sendingWhileRunning = $1 })
        ]
        for (name, set) in blockers {
            set(policy, true)
            for phase in allPhases() {
                policy.phase = phase
                expect(!policy.canSend && !policy.canSendWhileRunning,
                       "\(name) must prevent network mutation in \(phase)")
                expect(policy.canAcceptMessage,
                       "\(name) cannot prevent durable local message admission")
            }
            set(policy, false)
        }

        let receipt = NativeChatModel.PendingSend(id: "local-pending", text: "pending",
            attachments: [], composerText: "pending", historyEnd: 0,
            knownIDs: [], createdAt: 1, origin: .userInput)
        policy.pendingSend = receipt
        policy.pendingAbsent = true
        policy.gate.pending = .absent
        for phase in allPhases() {
            policy.phase = phase
            expect(!policy.canSend && !policy.canSendWhileRunning,
                   "unretired receipt prevents a new network mutation")
            expect(policy.canResendPending == (phase == .idle),
                   "explicit positive absence proof only permits idle resend")
        }
        policy.pendingAbsent = false
        policy.phase = .idle
        expect(!policy.canResendPending, "unknown delivery cannot be replayed")
        policy.disconnect()

        // MARK: activity 优先级（既有断言依赖这个顺序）

        let model = NativeChatModel(sessionID: "phase", api: PhaseOnlyService())
        model.readOnly = false
        model.transition(to: .idle)
        expect(model.activity == .ready, "idle with a writable session is ready")
        model.transition(to: .reconnecting)
        expect(model.activity == .reconnecting, "reconnecting outranks ready")
        model.transition(to: .streaming(connected: false))
        expect(model.activity == .connecting, "an attached stream without frames says connecting")
        model.transition(to: .streaming(connected: true))
        expect(model.activity == .replying, "a connected stream says replying")
        model.transition(to: .stopping)
        expect(model.activity == .stopping, "stopping outranks the running turn")
        model.transition(to: .needsLogin)
        expect(model.activity == .needsLogin, "an expired session outranks everything")
        model.transition(to: .idle)
        // 暂停是与相位正交的事实，且优先级高于相位自身。
        model.transition(to: .streaming(connected: true))
        model.suspended = true
        expect(model.activity == .suspended, "suspension overrides a live turn")
        model.suspended = false
        // 只读会话：相位静止但后端说不可写。
        model.transition(to: .idle)
        model.readOnly = true
        expect(model.activity == .readOnly, "a read-only session reports read-only, not ready")

        // MARK: transition 幂等且不改动等价相位

        model.readOnly = false
        model.transition(to: .idle)
        model.transition(to: .idle)
        expect(model.phase == .idle, "transition to the same phase is a no-op")

        // build179: Run/Session/instance/generation must ALL agree.
        let context = ChatRunContext(instanceScope: "host-a/account-a",
                                     sessionID: "session-a", runID: "run-7", revision: 17)
        expect(context.matches(instanceScope: "host-a/account-a", sessionID: "session-a",
                               runID: "run-7", revision: 17, suspended: false),
               "same run, session, instance and revision is current")
        expect(!context.matches(instanceScope: "host-b/account-a", sessionID: "session-a",
                                runID: "run-7", revision: 17, suspended: false),
               "old instance callback cannot mutate a new instance")
        expect(!context.matches(instanceScope: "host-a/account-a", sessionID: "session-b",
                                runID: "run-7", revision: 17, suspended: false),
               "old session callback cannot mutate a new session")
        expect(!context.matches(instanceScope: "host-a/account-a", sessionID: "session-a",
                                runID: "run-8", revision: 17, suspended: false),
               "old run callback cannot mutate a newer run")
        expect(!context.matches(instanceScope: "host-a/account-a", sessionID: "session-a",
                                runID: "run-7", revision: 18, suspended: false),
               "stale async generation is rejected")
        expect(!context.matches(instanceScope: "host-a/account-a", sessionID: "session-a",
                                runID: "run-7", revision: 17, suspended: true),
               "suspended controller rejects callbacks")
        // Exhaust the stop/identity/history/queue fact combinations.
        for stop in [false, true] {
            for sameRun in [false, true] {
                for terminal in [false, true] {
                    for history in [false, true] {
                        for successful in [false, true] {
                            for uncertain in [false, true] {
                                for userPaused in [false, true] {
                                    for recoveryPaused in [false, true] {
                                        let action = ChatRuntimeCoordinator.terminalAction(
                                            stopPending: stop, sameRun: sameRun,
                                            terminalFrame: terminal, finalHistoryConfirmed: history,
                                            successful: successful, uncertain: uncertain,
                                            userPaused: userPaused, recoveryPaused: recoveryPaused)
                                        let safe = !stop && sameRun && terminal && history && !uncertain
                                        if stop {
                                            expect(action == .verifyStop,
                                                   "STOP outranks all concurrent terminal facts")
                                        } else if !safe {
                                            expect(action == .keepLocked,
                                                   "incomplete evidence cannot release queued POST")
                                        } else {
                                            expect(action == ((successful && !userPaused && !recoveryPaused)
                                                   ? .finishAndDispatch : .finishWithoutDispatch),
                                                   "only verified success may auto-dispatch")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        print("PHASE_PASS \(checks) assertions")
    }

    /// 所有不带关联值的相位（用于穷举谓词）。带关联值的单独按语义构造。
    static func allPhases() -> [ChatPhase] {
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        return [.idle,
                .cached(savedAt: stamp, syncing: false),
                .cached(savedAt: stamp, syncing: true),
                .loading, .syncing, .reconnecting, .submitting,
                .streaming(connected: false), .streaming(connected: true),
                .stopping, .needsLogin]
    }
}

/// 相位测试只读状态、不发请求：所有必需方法都直接失败，避免误触发网络路径。
/// `requiresAuthentication` / `steerNativeTurn` / `approveNativeTurn` /
/// 带附件的 `startNativeTurn` 走协议默认实现，这里不必重复声明。
private final class PhaseOnlyService: NativeChatService {
    func history(sessionID: String, before: Int?) async throws -> ChatSnapshot {
        throw URLError(.unsupportedURL)
    }
    func startNativeTurn(sessionID: String, text: String) async throws -> String {
        throw URLError(.unsupportedURL)
    }
    func stopNativeTurn(streamID: String) async throws { throw URLError(.unsupportedURL) }
    func streamNativeTurn(streamID: String, lastEventID: String?,
                          onFrame: (SSEFrame) async throws -> Bool) async throws {
        throw URLError(.unsupportedURL)
    }
}
