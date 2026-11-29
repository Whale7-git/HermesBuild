import Foundation

extension ModelTests {
    @MainActor static func outboxDeliveryTests() {
        let model = NativeChatModel(sessionID: "policy", api: DeliveryPolicyService())
        model.readOnly = false
        var checks = 0
        func expect(_ condition: @autoclosure () -> Bool, _ why: String) {
            checks += 1
            precondition(condition(), why)
        }
        // Exercise the real model's admission and POST checks, with no
        // synthetic aggregate gate duplicating the production policy.
        expect(model.canSend && model.canAcceptMessage, "initial message may be admitted and dispatched")
        for outcome in [RunTerminalStatus.completed, .failed, .cancelled, .interrupted] {
            model.observedRun = .settled(runID: "r", outcome: outcome)
            for fresh in [false, true] {
                model.historyFresh = fresh
                expect(model.canSend && !model.uncertain, "terminal authority is independent of history")
                for pending in [OutboxDeliveryDisposition.reconciling, .awaitingDecision, .acceptedUnretired] {
                    model.submissionDisposition = pending
                    expect(!model.canSend && model.canAcceptMessage, "unresolved POST prevents duplicate mutation, not admission")
                }
                model.submissionDisposition = .absent
                expect(model.canSend, "positive absence removes the delivery constraint")
                model.submissionDisposition = .none
                model.outboxStorageHealth = .degraded(reason: "disk")
                expect(!model.canSend && model.canAcceptMessage, "failed receipt persistence does not prevent new local admission")
                model.outboxStorageHealth = .ok
            }
        }
        for run in [GatewayRunObservation.active(runID: "r"), .unknown(runID: "r"), .unknown(runID: nil)] {
            model.observedRun = run
            expect(!model.canSend && model.canAcceptMessage, "Run observation cannot block composer admission")
        }
        model.observedRun = .settled(runID: "r", outcome: .completed)
        for late in [GatewayRunObservation.unknown(runID: "r"), .unknown(runID: nil),
                     .active(runID: "r"), .settled(runID: "r", outcome: .failed), .none] {
            model.observedRun.observe(late)
            expect(model.observedRun == .settled(runID: "r", outcome: .completed),
                   "late same-Run observation cannot revoke terminal authority")
        }
        model.observedRun = .none
        model.observedRun.observe(.unknown(runID: "r2"))
        expect(!model.canSend && model.canAcceptMessage, "new unresolved Run blocks only network mutation")
        model.observedRun.observe(.settled(runID: "r2", outcome: .cancelled))
        expect(model.canSend && model.canAcceptMessage, "exact terminal settles independently")
        model.disconnect()
        print("OUTBOX_DELIVERY_POLICY_PASS \(checks) checks")
    }
}

@MainActor final class DeliveryPolicyService: NativeChatService {
    func history(sessionID: String, before: Int?) async throws -> ChatSnapshot { throw URLError(.unsupportedURL) }
    func startNativeTurn(sessionID: String, text: String) async throws -> String { throw URLError(.unsupportedURL) }
    func stopNativeTurn(streamID: String) async throws { throw URLError(.unsupportedURL) }
    func streamNativeTurn(streamID: String, lastEventID: String?,
                          onFrame: (SSEFrame) async throws -> Bool) async throws {
        throw URLError(.unsupportedURL)
    }
}
