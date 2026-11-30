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

        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        expect(!ConversationReadActivity.idle.isSyncing, "idle content does not sync")
        expect(ConversationReadActivity.initial.isSyncing && ConversationReadActivity.refresh.isSyncing,
               "initial and silent content reads report progress")
        expect(!ConversationReadActivity.cached(savedAt: stamp, syncing: false).isSyncing,
               "cached content can be shown without a request")
        expect(ConversationReadActivity.cached(savedAt: stamp, syncing: true).cachedSince == stamp,
               "cached content retains the exact timestamp during refresh")

        // Verify the actual production model rather than a second
        // independently constructed set of state/policy facts.
        let policy = NativeChatModel(sessionID: "policy", api: PhaseOnlyService())
        policy.conversationStore.executionAuthorityVerified = true
        policy.readOnly = false
        for fixture in operationFixtures() {
            fixture.apply(to: policy)
            expect(policy.canAcceptMessage, "local admission remains available in \(fixture.name)")
            expect(policy.canSend == fixture.canDispatch,
                   "network dispatch needs verified authority, got \(fixture.name)")
            expect(policy.canSendWhileRunning == fixture.canSteer, "steering follows actual stream ownership")
            expect(!policy.canResendPending, "no pending receipt means no resend")
        }

        let blockers: [(String, (NativeChatModel, Bool) -> Void)] = [
            ("readOnly", { $0.readOnly = $1 }),
            ("uncertain", { model, blocked in
                if blocked { model.observedRun.observe(.unknown(runID: "unknown")) }
                else { model.observedRun = .none }
            }),
            ("suspended", { $0.suspended = $1 }),
            ("reconciling", { $0.reconciling = $1 }),
            ("sendingWhileRunning", { $0.sendingWhileRunning = $1 })
        ]
        for (name, set) in blockers {
            set(policy, true)
            for fixture in operationFixtures() {
                fixture.apply(to: policy)
                expect(!policy.canSend && !policy.canSendWhileRunning,
                       "\(name) must prevent network mutation in \(fixture.name)")
                expect(policy.canAcceptMessage,
                       "\(name) cannot prevent durable local message admission")
            }
            set(policy, false)
        }

        let receipt = NativeChatModel.PendingSend(id: "local-pending", text: "pending",
            attachments: [], composerText: "pending", historyEnd: 0,
            knownIDs: [], createdAt: 1, origin: .userInput)
        policy.restorePendingSendForTesting(receipt)
        policy.pendingAbsent = true
        policy.submissionDisposition = .absent
        for fixture in operationFixtures() {
            fixture.apply(to: policy)
            expect(!policy.canSend && !policy.canSendWhileRunning,
                   "unretired receipt prevents a new network mutation")
            expect(policy.canResendPending == fixture.canDispatch,
                   "explicit positive absence proof only permits idle resend")
        }
        policy.pendingAbsent = false
        operationFixtures()[0].apply(to: policy)
        expect(!policy.canResendPending, "unknown delivery cannot be replayed")
        policy.disconnect()

        // MARK: activity 优先级（既有断言依赖这个顺序）

        let model = NativeChatModel(sessionID: "phase", api: PhaseOnlyService())
        model.readOnly = false
        operationFixtures()[0].apply(to: model)
        expect(model.activity == .ready, "idle with a writable session is ready")
        model.streamActivity = .reconnecting
        expect(model.activity == .reconnecting, "reconnecting outranks ready")
        model.streamActivity = .streaming(connected: false)
        expect(model.activity == .connecting, "an attached stream without frames says connecting")
        model.streamActivity = .streaming(connected: true)
        expect(model.activity == .replying, "a connected stream says replying")
        model.historyReadActivity = .refresh
        expect(model.running && model.syncing && model.streamConnected && model.canAcceptMessage,
               "content progress does not reset the live transport or input")
        model.historyReadActivity = .idle
        model.streamActivity = .stopping
        expect(model.activity == .stopping, "stopping outranks the running turn")
        model.authenticationRequired = true
        expect(model.activity == .needsLogin, "an expired session outranks everything")
        operationFixtures()[0].apply(to: model)
        // 暂停是与相位正交的事实，且优先级高于相位自身。
        model.streamActivity = .streaming(connected: true)
        model.suspended = true
        expect(model.activity == .suspended, "suspension overrides a live turn")
        model.suspended = false
        // 只读会话：相位静止但后端说不可写。
        operationFixtures()[0].apply(to: model)
        model.readOnly = true
        expect(model.activity == .readOnly, "a read-only session reports read-only, not ready")

        // MARK: transition 幂等且不改动等价相位

        model.readOnly = false
        operationFixtures()[0].apply(to: model)
        operationFixtures()[0].apply(to: model)
        expect(model.dispatchIdle, "transition to the same phase is a no-op")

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

    struct OperationFixture {
        let name: String
        var history: ConversationReadActivity = .idle
        var stream: GatewayStreamActivity = .detached
        var submitting = false
        var auth = false
        var canDispatch = false
        var canSteer = false
        @MainActor func apply(to model: NativeChatModel) {
            model.historyReadActivity = history
            model.streamActivity = stream
            model.submitting = submitting
            model.authenticationRequired = auth
        }
    }

    static func operationFixtures() -> [OperationFixture] {
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        return [
            .init(name: "idle", canDispatch: true),
            .init(name: "cached", history: .cached(savedAt: stamp, syncing: false)),
            .init(name: "cached-refresh", history: .cached(savedAt: stamp, syncing: true)),
            .init(name: "initial-history", history: .initial),
            .init(name: "refresh", history: .refresh),
            .init(name: "reconnecting", stream: .reconnecting),
            .init(name: "submitting", submitting: true),
            .init(name: "connecting", stream: .streaming(connected: false), canSteer: true),
            .init(name: "streaming", stream: .streaming(connected: true), canSteer: true),
            .init(name: "stop", stream: .stopping),
            .init(name: "auth", auth: true)
        ]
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
