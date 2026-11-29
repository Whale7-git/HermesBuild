import Foundation

var checks = 0
func expect(_ value: @autoclosure () -> Bool, _ message: String) {
    checks += 1
    if !value() { print("FAIL: \(message)"); exit(1) }
}

expect(!HomeTurnPolicy.canSubmit(text: "  \n", creating: false, needsSetup: false),
       "whitespace-only home input does not create a server session")
expect(!HomeTurnPolicy.canSubmit(text: "hello", creating: true, needsSetup: false),
       "double taps during creation cannot open a second request")
expect(!HomeTurnPolicy.canSubmit(text: "hello", creating: false, needsSetup: true),
       "unconfigured backend cannot start a chat")
expect(HomeTurnPolicy.canSubmit(text: "你好", creating: false, needsSetup: false),
       "Unicode text is eligible for first-turn submission")
expect(HomeTurnPolicy.canStartAttachment(creating: false, needsSetup: false),
       "attachment can open a session without first sending blank content")
expect(!HomeTurnPolicy.canStartAttachment(creating: true, needsSetup: false),
       "attachment tap during session creation cannot race a second session")
expect(!HomeTurnPolicy.canStartAttachment(creating: false, needsSetup: true),
       "attachment cannot create an unconfigured remote session")
expect(HomeTurnPolicy.modelIsUnambiguous(nil, matchingCount: 0),
       "server default requires no model catalog")
expect(HomeTurnPolicy.modelIsUnambiguous("unique", matchingCount: 1),
       "single model identifier can be passed to create")
expect(!HomeTurnPolicy.modelIsUnambiguous("duplicate", matchingCount: 2),
       "same model name on two providers must not be guessed")
expect(!HomeTurnPolicy.modelIsUnambiguous("missing", matchingCount: 0),
       "stale model catalog selection is rejected")

let item = HomeTurnHandoff(instanceID: "instance-a", accountScope: "account-1",
                           sessionID: "session-99", text: "hello first")
var claimed = HomeTurnClaim()
claimed.arm(item)
expect(claimed.claim(instanceID: "instance-a", accountScope: "account-1",
                     sessionID: "session-99") == "hello first",
       "same instance/account/session claims the exact first message")
expect(claimed.claim(instanceID: "instance-a", accountScope: "account-1",
                     sessionID: "session-99") == nil,
       "a second mount cannot send the original POST again")
for (instance, account, session) in [
    ("instance-b", "account-1", "session-99"),
    ("instance-a", "account-2", "session-99"),
    ("instance-a", "account-1", "session-100")
] {
    claimed.arm(item)
    expect(claimed.claim(instanceID: instance, accountScope: account,
                         sessionID: session) == nil,
           "stale or cross-scope chat cannot claim first-turn text")
    expect(claimed.pending == nil,
           "identity mismatch burns the handoff, never retains it for a future view")
}
claimed.arm(item)
claimed.cancel()
expect(claimed.claim(instanceID: "instance-a", accountScope: "account-1",
                     sessionID: "session-99") == nil,
       "user navigation cancels a not-yet-delivered handoff")
claimed.arm(item)
claimed.arm(.init(instanceID: "instance-a", accountScope: "account-1",
                  sessionID: "session-100", text: "newest"))
expect(claimed.claim(instanceID: "instance-a", accountScope: "account-1",
                     sessionID: "session-99") == nil,
       "only the newest explicitly created session owns pending delivery")

let attachmentIntent = HomeAttachmentIntent(id: UUID(), instanceID: "instance-a",
    accountScope: "account-1", sessionID: "session-99")
var attachmentState = HomeAttachmentIntentState(pending: attachmentIntent)
expect(attachmentState.shouldOpen(available: true, presenting: false, readOnly: false,
    recovering: false, importing: false),
    "an intent armed before first mount opens once the real picker exists")
attachmentState.present(attachmentIntent.id)
expect(attachmentState.pending == nil && attachmentState.presented == attachmentIntent.id,
       "the source chooser consumes the AppState request only when it is presented")
expect(!attachmentState.shouldOpen(available: true, presenting: false, readOnly: false,
    recovering: false, importing: false),
    "a redraw cannot present a previously handled intent again")
attachmentState.finishPresentation(attachmentIntent.id)
expect(attachmentState.presented == nil,
       "dismissing the chooser clears its presentation without replaying the request")
attachmentState = HomeAttachmentIntentState(pending: attachmentIntent)
attachmentState.present(UUID())
expect(attachmentState.pending == attachmentIntent,
       "a stale presentation cannot consume a newer or different Session request")
expect(HomeAttachmentIntentPolicy.shouldOpen(attachmentIntent,
    available: true, presenting: false, readOnly: false, recovering: false, importing: false),
    "an intent armed before first mount opens once the real picker exists")
for condition in [(false, false, false, false, false), (true, true, false, false, false),
                  (true, false, true, false, false), (true, false, false, true, false),
                  (true, false, false, false, true)] {
    expect(!HomeAttachmentIntentPolicy.shouldOpen(attachmentIntent,
        available: condition.0, presenting: condition.1, readOnly: condition.2,
        recovering: condition.3, importing: condition.4),
        "an unavailable or occupied composer keeps the explicit handoff for retry")
}
expect(attachmentIntent.owns(instanceID: "instance-a", accountScope: "account-1", sessionID: "session-99"),
       "the attachment handoff has exact instance, account and Session ownership")
for (instance, account, session) in [
    ("instance-b", "account-1", "session-99"),
    ("instance-a", "account-2", "session-99"),
    ("instance-a", "account-1", "session-100")
] {
    expect(!attachmentIntent.owns(instanceID: instance, accountScope: account, sessionID: session),
           "a pending attachment request cannot open in another account, instance or Session")
}

print("HOME_FLOW_PASS \(checks) assertions")
