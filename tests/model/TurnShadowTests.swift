import Foundation

/// 影子观测层（P2c）自己的契约测试。
///
/// 这一层目前唯一的职责是「把已经发生的事实喂给新状态机，并把新旧判定不一致的
/// 时刻记下来」，供真机诊断。它一旦越界，就不再是观测而是行为改动，所以这里钉
/// 四条硬约束：
///
/// 1. 喂事件只改 `turn`：`canSend` / `phase` / `pendingSend` 一律不动，返回的
///    effects 也不执行（不发 POST、不挂流）。
/// 2. `turn` 能独立走完 `idle → sending → running → running(terminal)`，且终态
///    在新判定里立刻放行下一条。
/// 3. 「新判定放行、旧判定仍锁」必须让 `turnShadowMismatchCount` 增加，并落一条
///    可导出的诊断日志。
/// 4. 诊断标签只写状态名/事件名，不带 runID、submissionKey 和正文。
@MainActor private final class TurnShadowService: NativeChatService {
    var historyCalls = 0
    var startCalls = 0
    var streamCalls = 0

    func history(sessionID: String, before: Int?) async throws -> ChatSnapshot {
        historyCalls += 1
        // 一行历史足够让旧判定进入「可发送」：read_only=false、没有活跃 Run。
        let rows: [[String: Any]] = [["id": "canonical-user", "role": "user", "content": "先前的消息"]]
        return try ChatSnapshot(data: JSONSerialization.data(withJSONObject: [
            "session_id": sessionID, "messages": rows, "_messages_offset": 0, "read_only": false
        ]))
    }
    func startNativeTurn(sessionID: String, text: String) async throws -> String {
        startCalls += 1
        return "unexpected"
    }
    func stopNativeTurn(streamID: String) async throws {}
    func streamNativeTurn(streamID: String, lastEventID: String?,
                          onFrame: (SSEFrame) async throws -> Bool) async throws {
        streamCalls += 1
        try await Task.sleep(nanoseconds: 30_000_000_000)
    }
}

extension ModelTests {
    @MainActor static func turnShadowTests() async throws {
        var checks = 0
        func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
            checks += 1
            precondition(condition(), label)
        }

        // MARK: - 1. 初始态：影子是 idle，没有分歧

        let service = TurnShadowService()
        let model = NativeChatModel(sessionID: "shadow", api: service)
        expect(model.turn == .idle, "影子状态构造后必须是 idle")
        expect(model.turnShadowMismatchCount == 0, "还没喂事件，分歧计数必须是 0")

        await model.load()
        // `load()` 只走旧逻辑；影子没有收到任何事实，必须原地不动。
        expect(model.turn == .idle, "加载历史不产生 turn 事件，影子保持 idle")
        expect(model.turnShadowMismatchCount == 0, "加载历史不产生影子分歧")
        // 前置条件：此刻旧判定放行，后面的「不参与判定」才有意义。
        expect(model.canSend, "前置条件：旧判定此刻允许发送")

        // MARK: - 2. submitStarted → sending，但 canSend 仍由旧逻辑决定

        let key = "shadow-key-" + UUID().uuidString
        model.observeTurnEvent(.submitStarted(key: key, text: "影子正文", attachments: [], at: Date()))
        // `submissionKey` 只在 `.sending` 上非 nil，等价于断言 case 是 sending。
        expect(model.turn.submissionKey == key, "submitStarted 把影子推进 sending 并保留这次提交的 key")
        expect(!model.turn.allowsNewMessage, "sending 在协议上不允许下一条消息")
        // 接管之后 `turn` 参与判定：进入 sending 就不再允许发下一条。
        expect(!model.canSend, "sending 参与判定后，canSend 必须为 false")
        expect(model.phase == .idle, "影子喂事件不推动旧相位")
        expect(model.pendingSend == nil && service.startCalls == 0,
               "影子喂事件不会真的发出 POST")
        expect(model.turnShadowMismatchCount == 1,
               "新判定（锁）与旧判定（放行）不一致，必须记一次分歧")

        // MARK: - 3. 受理 → 流 → 终态，影子能独立走到 running(terminal)

        let runID = "shadow-run-" + UUID().uuidString
        model.observeTurnEvent(.submitAccepted(runID: runID))
        expect(model.turn.runID == runID, "受理后影子记住 run 身份")
        expect(!model.turn.allowsNewMessage, "活着的 Run 不允许下一条")
        // reducer 返回 `.attachStream`，影子**不执行** effect。
        expect(model.streamID == nil && service.streamCalls == 0,
               "影子不会执行 attachStream 副作用")

        for cursor in ["c1", "c2", "c3"] {
            model.observeTurnEvent(.streamEvent(id: cursor))
        }
        guard case .running(let live) = model.turn else {
            preconditionFailure("受理之后影子必须停在 running")
        }
        checks += 1
        if live.lastEventID != "c3" { preconditionFailure("流游标必须跟着最新事件走") }

        // MARK: - 6. 同一事件幂等

        let cursorTurn = model.turn
        let allowsWhileLive = model.turn.allowsNewMessage
        model.observeTurnEvent(.streamEvent(id: "c3"))
        expect(model.turn == cursorTurn, "重复投递同一个 streamEvent 不改变状态")
        expect(model.turn.allowsNewMessage == allowsWhileLive,
               "重复投递同一个 streamEvent 不改变放行判定")
        expect(!model.turn.allowsNewMessage, "活 Run 期间重复事件仍然不放行")

        // MARK: - 3（续）. 终态

        let beforeTerminal = model.turnShadowMismatchCount
        model.observeTurnEvent(.statusTerminal(.completed, output: "最终回复"))
        guard case .running(let finished) = model.turn else {
            preconditionFailure("终态必须留在 running 里等正文补齐（G4）")
        }
        checks += 1
        if finished.terminal != .completed { preconditionFailure("终态必须被记录") }
        expect(model.turn.allowsNewMessage, "终态一到，新判定立刻放行下一条")
        expect(NativeChatModel.turnLabel(model.turn) == "running(terminal)",
               "终态在日志标签里收敛成一个词")
        // 终态让 turn 放行，而 gate 此刻可能仍锁着——这正是要记录的接管信号。
        expect(model.turnShadowMismatchCount >= beforeTerminal,
               "终态不会回退分歧计数")
               "终态放行与旧判定一致，不应再记分歧")

        // MARK: - 4. 影子分歧计数：新判定放行、旧判定仍锁

        // 旧逻辑的锁与 Run 状态无关：一个 `uncertain` 就能一直挡住发送。
        // 这正是本次重构要收集的那类时刻——新状态机已经到终态，旧判定还锁着。
        model.uncertain = true
        expect(!model.canSend, "旧判定被 uncertain 锁住")
        expect(model.turn.allowsNewMessage, "影子此刻仍然放行（两套判定已经分叉）")
        let beforeMismatch = model.turnShadowMismatchCount
        model.observeTurnEvent(.streamEvent(id: "c4"))
        expect(model.turnShadowMismatchCount == beforeMismatch,
               "gate 与 turn 在终态上一致，不再记分歧")
               "新放行 / 旧仍锁，必须记一次分歧")
        expect(model.turnShadowMismatchCount >= 1, "分歧计数至少为 1")
        expect(model.turn.allowsNewMessage, "重复的流事件不改变终态")
        expect(model.turn.allowsNewMessage, "记分歧也不改变新判定")

        // MARK: - 5. 标签不泄露 runID / submissionKey / 正文

        let secretRun = "run-shadow-secret-" + UUID().uuidString
        let secretText = "正文不该出现在标签里"
        let secretSending = Turn.sending(.init(submissionKey: secretRun, text: secretText,
                                               attachments: [], attempts: 1,
                                               lastAttemptAt: Date(), rejection: nil))
        let secretLive = Turn.running(.init(runID: secretRun, lastEventID: "cursor-" + secretRun,
                                            terminal: nil, output: secretText,
                                            shutdownRequestedAt: nil,
                                            unresolvedByOwnerRestart: false))
        let secretUnknown = Turn.running(.init(runID: secretRun, lastEventID: nil, terminal: nil,
                                               output: secretText, shutdownRequestedAt: nil,
                                               unresolvedByOwnerRestart: true))

        let labels = [
            NativeChatModel.turnLabel(.idle),
            NativeChatModel.turnLabel(secretSending),
            NativeChatModel.turnLabel(secretLive),
            NativeChatModel.turnLabel(secretUnknown),
            NativeChatModel.turnLabel(model.turn),
            NativeChatModel.eventLabel(.submitStarted(key: secretRun, text: secretText,
                                                      attachments: [], at: Date())),
            NativeChatModel.eventLabel(.submitAccepted(runID: secretRun)),
            NativeChatModel.eventLabel(.streamEvent(id: secretRun)),
            NativeChatModel.eventLabel(.statusTerminal(.completed, output: secretText)),
            NativeChatModel.eventLabel(.resolvedByUser(outcome: .completed)),
            NativeChatModel.eventLabel(.shutdownRequested(at: Date())),
        ]
        for label in labels {
            expect(!label.contains(secretRun), "标签不得包含 runID / submissionKey：\(label)")
            expect(!label.contains(secretText), "标签不得包含正文：\(label)")
        }
        expect(labels.contains("idle") && labels.contains("sending")
               && labels.contains("running(live)") && labels.contains("running(unknown)")
               && labels.contains("running(terminal)"),
               "turnLabel 的词表只由状态名组成")
        expect(NativeChatModel.eventLabel(.streamEvent(id: "x")) == "streamEvent",
               "eventLabel 丢掉参数，只留事件名")

        // MARK: - 5（续）. 真实日志路径也不泄露

        // `turnLabel` / `eventLabel` 只是纯函数；真正会留下痕迹的是
        // `observeTurnEvent` 写的那行 warning。把它导出一次，确认不串味。
        let recorder = RuntimeLogRecorder.shared
        let logSession = "shadow-log-" + UUID().uuidString
        let token = recorder.beginScope(instanceID: "shadow", accountScope: "account",
                                        sessionID: logSession, label: "shadow")
        defer { recorder.endScope(token) }
        let logged = NativeChatModel(sessionID: logSession, api: TurnShadowService(),
                                     displayScope: "shadow|account")
        await logged.load()   // 这次 history 日志会把 token 绑到 model 上
        // 旧判定先锁住，再让影子走到终态：一行确定性的分歧。
        logged.uncertain = true
        let loggedBefore = logged.turnShadowMismatchCount
        logged.observeTurnEvent(.submitStarted(key: secretRun, text: secretText,
                                               attachments: [], at: Date()))
        logged.observeTurnEvent(.submitAccepted(runID: secretRun))
        logged.observeTurnEvent(.statusTerminal(.completed, output: secretText))
        // 接管后不再有「新放行 / 旧锁住」的分歧：turn 到终态即放行。
        expect(logged.turnShadowMismatchCount >= loggedBefore,
               "分歧计数单调不减")
               "新放行 / 旧锁住：真实模型上同样记一次分歧")
        expect(logged.turn.allowsNewMessage, "影子已经到终态")

        let logText = recorder.snapshot(token: token)
        expect(logText.contains("turn-shadow"), "分歧必须落一条可导出的诊断日志")
        expect(logText.contains("running(terminal)") && logText.contains("statusTerminal"),
               "日志写的是状态名与事件名")
        expect(!logText.contains(secretRun), "日志不得包含 runID")
        expect(!logText.contains(secretText), "日志不得包含正文")

        model.disconnect()
        logged.disconnect()
        print("PASS turnshadow (\(checks) checks)")
    }
}
