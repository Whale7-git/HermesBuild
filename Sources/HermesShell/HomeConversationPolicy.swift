import Foundation

struct HomeTurnHandoff: Equatable, Sendable {
    let instanceID: String
    let accountScope: String
    let sessionID: String
    let text: String
}

struct HomeTurnClaim {
    private(set) var pending: HomeTurnHandoff?

    mutating func arm(_ turn: HomeTurnHandoff) {
        pending = turn
    }

    mutating func claim(instanceID: String, accountScope: String,
                        sessionID: String) -> String? {
        guard let turn = pending else { return nil }
        pending = nil
        guard turn.instanceID == instanceID, turn.accountScope == accountScope,
              turn.sessionID == sessionID else { return nil }
        return turn.text
    }

    mutating func cancel() { pending = nil }
}

enum HomeTurnPolicy {
    static func canSubmit(text: String, creating: Bool, needsSetup: Bool) -> Bool {
        !creating && !needsSetup
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func canStartAttachment(creating: Bool, needsSetup: Bool) -> Bool {
        !creating && !needsSetup
    }

    static func modelIsUnambiguous(_ model: String?, matchingCount: Int) -> Bool {
        model == nil || matchingCount == 1
    }
}

struct HomeAttachmentIntent: Equatable {
    let id: UUID
    let instanceID: String
    let accountScope: String
    let sessionID: String

    func owns(instanceID: String, accountScope: String, sessionID: String) -> Bool {
        self.instanceID == instanceID && self.accountScope == accountScope && self.sessionID == sessionID
    }
}

struct HomeAttachmentIntentState: Equatable {
    var pending: HomeAttachmentIntent?
    private(set) var presented: UUID?

    mutating func present(_ id: UUID) {
        guard pending?.id == id else { return }
        pending = nil
        presented = id
    }

    mutating func finishPresentation(_ id: UUID) {
        guard presented == id else { return }
        presented = nil
    }

    func shouldOpen(available: Bool, presenting: Bool, readOnly: Bool,
                    recovering: Bool, importing: Bool) -> Bool {
        guard let pending else { return false }
        return available && !presenting && !readOnly && !recovering && !importing &&
            presented != pending.id
    }
}

enum HomeAttachmentIntentPolicy {
    static func shouldOpen(_ intent: HomeAttachmentIntent,
                           available: Bool, presenting: Bool, readOnly: Bool,
                           recovering: Bool, importing: Bool) -> Bool {
        let state = HomeAttachmentIntentState(pending: intent)
        return state.shouldOpen(available: available, presenting: presenting,
                                readOnly: readOnly, recovering: recovering, importing: importing)
    }
}
