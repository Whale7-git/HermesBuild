import Foundation

/// The app, not the user, owns bounded GET-only status reconciliation.
/// Test the actual NativeChatModel task against a deterministic fake gateway.
extension ModelTests {
    @MainActor static func automaticReconciliationTests() async throws {
        let service = ActivityRecoveryService()
        service.separatesRunAndHistory = true
        service.runEvidence = .unknown
        let model = NativeChatModel(sessionID: "activity", api: service)
        precondition(model.automaticReconciliationDelay(attempt: 0, failures: 0) == 1_000_000_000)
        precondition(model.automaticReconciliationDelay(attempt: 10_000, failures: 0) == 3_000_000_000,
                     "healthy long-running recovery must stay responsive")
        precondition(model.automaticReconciliationDelay(attempt: 10, failures: 99) == 60_000_000_000)
        model.setRecoveryPresentationVisible(false)
        precondition(model.automaticReconciliationDelay(attempt: 10, failures: 0) == 10_000_000_000)
        model.unavailableRunStatusID = "missing"
        precondition(model.automaticReconciliationDelay(attempt: 10, failures: 0) == 20_000_000_000)
        model.unavailableRunStatusID = nil
        model.setRecoveryPresentationVisible(true)
        model.automaticReconciliationSteadyNanoseconds = 4_000_000
        model.automaticReconciliationDelaysNanoseconds = [
            1_000_000, 2_000_000, 4_000_000
        ]

        // A failed content GET must not erase independently observed unknown
        // execution evidence or turn it into permission to POST.
        service.failHistory = true
        await model.load()
        precondition(model.uncertain && !model.canSend)
        let firstCalls = service.historyCalls
        service.failHistory = false
        service.runEvidence = .absent
        model.scheduleAutomaticReconciliation()
        let recovery = model.automaticReconciliationTask
        precondition(recovery != nil, "visible uncertain chat schedules its own GET")
        await recovery?.value
        precondition(service.historyCalls > firstCalls,
                     "automatic reconciliation must actually read history")
        precondition(!model.uncertain && model.canSend && service.postCalls == 0,
                     "canonical GET clears transient error without submitting a POST")
        precondition(model.automaticReconciliationTask == nil,
                     "completed reconciliation releases its single-flight owner")
        model.disconnect()

        // A persistent outage continues beyond the fast retry window and
        // never unlocks or replays. A later successful GET recovers it.
        let outage = ActivityRecoveryService()
        outage.separatesRunAndHistory = true
        outage.runEvidence = .unknown
        outage.failHistory = true
        let locked = NativeChatModel(sessionID: "activity", api: outage)
        locked.automaticReconciliationDelaysNanoseconds = [
            1_000_000, 2_000_000, 4_000_000
        ]
        locked.automaticReconciliationSteadyNanoseconds = 4_000_000
        await locked.load()
        locked.scheduleAutomaticReconciliation()
        try await eventually { outage.historyCalls >= 5 }
        precondition(outage.postCalls == 0 && locked.uncertain && !locked.canSend,
                     "after the fast window, keep the lock and continue read-only recovery")
        outage.failHistory = false
        outage.runEvidence = .absent
        try await eventually { !locked.uncertain && locked.canSend }
        precondition(outage.postCalls == 0, "steady retry resolves without POST")
        locked.disconnect()

        let cancelService = ActivityRecoveryService()
        cancelService.failHistory = true
        let cancelled = NativeChatModel(sessionID: "activity", api: cancelService)
        cancelled.automaticReconciliationDelaysNanoseconds = [2_000_000_000]
        await cancelled.load()
        cancelled.scheduleAutomaticReconciliation()
        let initialCalls = cancelService.historyCalls
        cancelled.disconnect()
        try await Task.sleep(nanoseconds: 10_000_000)
        precondition(cancelService.historyCalls == initialCalls &&
                     cancelled.automaticReconciliationTask == nil,
                     "leaving chat cancels retries without cross-session GETs")

        // An exact missing Run record must not cause endless polling or
        // imply terminal status. Reopening the presentation can retry it.
        do {
            let service = PendingRecoveryService()
            service.separatesRunAndHistory = true
            service.carriesRunSubmissionIdentity = true
            service.statusUnknown = true
            service.unavailableRunID = "expired-run"
            let model = NativeChatModel(sessionID: "test", api: service)
            model.automaticReconciliationSteadyNanoseconds = 1_000_000
            model.automaticReconciliationUnavailableNanoseconds = 1_000_000
            model.automaticReconciliationDelaysNanoseconds = [1_000_000]
            await model.load()
            precondition(model.uncertain && !model.canSend)
            let task = model.automaticReconciliationTask
            precondition(task != nil)
            await task?.value
            precondition(model.exhaustedUnavailableRunID == "expired-run" &&
                         model.automaticReconciliationTask == nil)
            let calls = service.historyCalls
            model.scheduleAutomaticReconciliation()
            try await Task.sleep(nanoseconds: 10_000_000)
            precondition(service.historyCalls == calls && service.startCalls == 0 &&
                         model.uncertain && !model.canSend,
                         "exhaustion stops queries, not the send safety lock")
            service.statusUnknown = false
            service.unavailableRunID = nil
            await model.refresh()
            precondition(model.canSend && service.startCalls == 0,
                         "a fresh authoritative result can recover without replay")
            model.disconnect()
        }
        print("MODEL_PASS exact unavailable Run has bounded automatic queries and explicit recovery")

        // A known missing POST is a user-choice boundary. The app must not
        // re-submit it merely because a timer or foreground refresh fired.
        let absent = FakeChatService()
        let noResend = NativeChatModel(sessionID: "test", api: absent)
        await noResend.load()
        noResend.draft = "please answer"
        absent.failStart = true
        _ = await noResend.send()
        precondition(absent.startCalls == 1 && noResend.pendingSend != nil)
        await noResend.refresh()
        precondition(noResend.pendingAbsent && noResend.canResendPending,
                     "authoritative absence leaves resend as an explicit choice")
        noResend.scheduleAutomaticReconciliation()
        precondition(noResend.automaticReconciliationTask == nil &&
                     absent.startCalls == 1,
                     "automatic worker must not resend a proven absent POST")
        noResend.disconnect()
        print("MODEL_PASS automatic read-only recovery, steady outage recovery and cancellation")
    }
}
