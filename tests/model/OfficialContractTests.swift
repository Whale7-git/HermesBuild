import Foundation

/// Protocol contracts that exercise production types. Network and delivery
/// contracts are exercised by Gateway, PendingRecovery and SendSafety suites.
extension ModelTests {
    @MainActor static func officialContractTests() {
        var checks = 0
        func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
            checks += 1
            precondition(condition(), label)
        }
        expect(RunTerminalStatus(rawValue: "unknown") == nil, "unknown is not terminal evidence")
        expect(RunTerminalStatus(rawValue: "started") == nil, "started is not terminal evidence")
        for outcome in [RunTerminalStatus.completed, .failed, .cancelled, .interrupted] {
            var gate = SendGate(run: .settled(runID: "r", outcome: outcome), historyFresh: false)
            expect(!gate.blocksNewTurn, "verified terminal is independent of content freshness")
            gate.pending = .acceptedUnretired
            expect(gate.blocksNewTurn, "unretired submission must remain locked")
            gate.pending = .none
            gate.store = .degraded(reason: "test")
            expect(gate.blocksNewTurn, "failed durable handoff must remain locked")
        }
        // 逐步求值再断言：`feed` 是 mutating，写进 autoclosure 里会让检查顺序变得含糊。
        var parser = SSEParser()
        let commentLine = parser.feed(line: ": keepalive")
        expect(commentLine == nil, "G5: a `:` comment line never becomes a frame")
        let commentBlockEnd = parser.feed(line: "")
        expect(commentBlockEnd == nil, "G5: a keepalive-only block emits nothing")
        _ = parser.feed(line: "event: token")
        _ = parser.feed(line: "data: {\"text\":\"a\"}")
        let afterComment = parser.feed(line: "")
        expect(afterComment?.event == "token" && afterComment?.data == "{\"text\":\"a\"}",
               "G5: a keepalive before a real frame leaves the payload intact")

        var midParser = SSEParser()
        _ = midParser.feed(line: "data: first")
        let midComment = midParser.feed(line: ": keepalive")
        expect(midComment == nil, "G5: a comment inside a frame is not a field")
        _ = midParser.feed(line: "data: second")
        let joined = midParser.feed(line: "")
        expect(joined?.data == "first\nsecond",
               "G5: a keepalive between data lines does not corrupt the payload")
        print("PASS production protocol contracts (\(checks) checks)")
    }
}
