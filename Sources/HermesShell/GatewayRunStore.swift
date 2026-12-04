import Foundation

@MainActor
final class GatewayRunStore {
    private let defaults: UserDefaults?
    private let key: String
    private let generationKey: String
    private let unresolvedKey: String
    private let terminalKey: String
    private let protectedOutputScope: (instance: String, account: String, root: URL)?
    private let userReleasedKey: String
    private let historySettledKey: String
    private var userReleased: [String: [String]] = [:]
    private var historySettled: [String: [String]] = [:]
    private var contentSettlements: [String: HistoryContentSettlement] = [:]
    private struct TerminalReceipt: Codable, Equatable {
        let runID: String
        let outcome: RunTerminalStatus
        var output: String? = nil
    }
    private var terminalReceipts: [String: TerminalReceipt] = [:]
    private var unresolved: [String: String]
    private let generation: String
    private var values: [String: String]

    private(set) var persistenceFailed = false

    private var didDiagnoseRetired = false

    init(scope: String?, defaults: UserDefaults = .standard,
         protectedOutputRoot: URL? = nil) {
        self.defaults = scope == nil ? nil : defaults
        if let root = protectedOutputRoot, let scope,
           let separator = scope.lastIndex(of: "|") {
            protectedOutputScope = (String(scope[..<separator]),
                String(scope[scope.index(after: separator)...]), root)
        } else {
            protectedOutputScope = nil
        }
        key = "HermesNative.gatewayRuns.v1." + (scope ?? "ephemeral")
        generationKey = "HermesNative.gatewayRunGeneration.v1." + (scope ?? "ephemeral")
        unresolvedKey = key + ".unresolved"
        terminalKey = key + ".terminals"
        userReleasedKey = key + ".userReleased"
        historySettledKey = key + ".historySettled"
        generation = defaults.string(forKey: generationKey) ?? UUID().uuidString
        if scope != nil { defaults.set(generation, forKey: generationKey) }
        values = scope == nil ? [:] : (defaults.dictionary(forKey: key) as? [String: String] ?? [:])
        unresolved = scope == nil ? [:] : (defaults.dictionary(forKey: unresolvedKey) as? [String: String] ?? [:])
        if protectedOutputScope != nil {
            let legacy = currentTerminals()
            if legacy.values.contains(where: { $0.output != nil }) &&
                !persistTerminals(legacy) { persistenceFailed = true }
        }
    }

    private func outputStore(sessionID: String) -> LocalDataFileStore? {
        guard let scope = protectedOutputScope else { return nil }
        return LocalDataFileStore(instanceID: scope.instance, accountScope: scope.account,
                                  sessionID: sessionID, rootDirectory: scope.root)
    }

    private var isValid: Bool {
        defaults == nil || defaults?.string(forKey: generationKey) == generation
    }

    private func current() -> [String: String] {
        guard isValid else {
            noteRetired()
            return [:]
        }
        if persistenceFailed { return values }
        if let defaults { return defaults.dictionary(forKey: key) as? [String: String] ?? [:] }
        return values
    }

    private func noteRetired() {
        guard !didDiagnoseRetired else { return }
        didDiagnoseRetired = true
        Self.diagnose("run records unavailable: generation rotated, this scope instance is retired")
    }

    private func persist(_ values: [String: String]) -> Bool {
        guard let defaults else { return true }
        defaults.set(values, forKey: key)
        _ = defaults.synchronize()
        let readBack = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        return readBack == values
    }

    func runID(for sessionID: String) -> String? { current()[sessionID] }

    func ownsUnknownResolutionCandidate(sessionID: String, runID: String) -> Bool {
        guard isValid, !persistenceFailed else { return false }
        let active = self.runID(for: sessionID)
        let retired = unresolvedRunID(for: sessionID)
        guard active == nil || active == runID, retired == nil || retired == runID else { return false }
        return active == runID || retired == runID
    }

    private func currentTerminals() -> [String: TerminalReceipt] {
        guard isValid else { return [:] }
        guard let defaults else { return terminalReceipts }
        guard let data = defaults.data(forKey: terminalKey) else { return [:] }
        return (try? JSONDecoder().decode([String: TerminalReceipt].self, from: data)) ?? [:]
    }

    private func persistTerminals(_ records: [String: TerminalReceipt]) -> Bool {
        guard isValid else { return false }
        guard let defaults else { terminalReceipts = records; return true }
        var metadata = records
        if protectedOutputScope != nil {
            for (sessionID, receipt) in records {
                if let text = receipt.output, !text.isEmpty {
                    guard let store = outputStore(sessionID: sessionID),
                          store.saveGatewayOutput(runID: receipt.runID, text: text).succeeded else { return false }
                }
                metadata[sessionID]?.output = nil
            }
        }
        guard let data = try? JSONEncoder().encode(metadata) else { return false }
        defaults.set(data, forKey: terminalKey)
        return defaults.data(forKey: terminalKey) == data
    }

    func terminalOutcome(sessionID: String, runID: String) -> RunTerminalStatus? {
        guard isValid, runID == current()[sessionID] || current()[sessionID] == nil,
              unresolvedRunID(for: sessionID).map({ $0 == runID }) ?? true,
              let receipt = currentTerminals()[sessionID], receipt.runID == runID else { return nil }
        return receipt.outcome
    }

    func sessionID(owning runID: String) -> String? {
        let matches = current().filter { $0.value == runID }.keys
        return matches.count == 1 ? matches.first : nil
    }

    private func currentUserReleased() -> [String: [String]] {
        guard isValid else { return [:] }
        if let defaults { return defaults.dictionary(forKey: userReleasedKey) as? [String: [String]] ?? [:] }
        return userReleased
    }

    func wasUserReleased(sessionID: String, runID: String) -> Bool {
        currentUserReleased()[sessionID]?.contains(runID) == true
    }

    private func currentHistorySettled() -> [String: [String]] {
        guard isValid else { return [:] }
        if let defaults {
            return defaults.dictionary(forKey: historySettledKey) as? [String: [String]] ?? [:]
        }
        return historySettled
    }

    func wasHistorySettled(sessionID: String, runID: String) -> Bool {
        currentHistorySettled()[sessionID]?.contains(runID) == true
    }

    func canSettleHistoryContent(sessionID: String, runID: String) -> Bool {
        isValid && !persistenceFailed && unresolvedRunID(for: sessionID) == runID &&
            (self.runID(for: sessionID).map { $0 == runID } ?? true)
    }

    func settledHistoryRunID(sessionID: String) -> String? {
        guard current()[sessionID] == nil, unresolvedRunID(for: sessionID) == nil,
              let settled = currentHistorySettled()[sessionID]?.last else { return nil }
        return settled
    }

    private var historySettlementKey: String { key + ".historySettlements" }

    private func currentHistorySettlements() -> [String: HistoryContentSettlement] {
        guard isValid else { return [:] }
        guard let defaults else { return contentSettlements }
        guard let data = defaults.data(forKey: historySettlementKey) else { return [:] }
        return (try? JSONDecoder().decode([String: HistoryContentSettlement].self, from: data)) ?? [:]
    }

    private func persistHistorySettlements(_ records: [String: HistoryContentSettlement]) -> Bool {
        guard isValid, let data = try? JSONEncoder().encode(records) else { return false }
        guard let defaults else {
            contentSettlements = records
            return true
        }
        defaults.set(data, forKey: historySettlementKey)
        return defaults.data(forKey: historySettlementKey) == data
    }

    private func historySettlementStorageKey(sessionID: String, runID: String) -> String {
        "\(sessionID.utf8.count):\(sessionID)\(runID.utf8.count):\(runID)"
    }

    func historySettlement(sessionID: String, runID: String) -> HistoryContentSettlement? {
        guard self.runID(for: sessionID) == runID ||
                unresolvedRunID(for: sessionID) == runID ||
                wasHistorySettled(sessionID: sessionID, runID: runID) else { return nil }
        return currentHistorySettlements()[
            historySettlementStorageKey(sessionID: sessionID, runID: runID)]
    }

    func restoreHistorySettlement(_ proof: HistoryContentSettlement,
                                  sessionID: String, runID: String) -> Bool {
        guard isValid, !runID.isEmpty, !wasUserReleased(sessionID: sessionID, runID: runID) else { return false }
        if let existing = historySettlement(sessionID: sessionID, runID: runID) {
            guard existing == proof else { return false }
            return settleHistoryContent(sessionID: sessionID, runID: runID)
        }
        var records = currentHistorySettlements()
        records[historySettlementStorageKey(sessionID: sessionID, runID: runID)] = proof
        guard persistHistorySettlements(records) else { persistenceFailed = true; return false }
        return settleHistoryContent(sessionID: sessionID, runID: runID)
    }

    @discardableResult
    func settleHistoryContent(sessionID: String, runID: String,
                              proof: HistoryContentSettlement? = nil) -> Bool {
        guard isValid, !persistenceFailed, !runID.isEmpty,
              self.runID(for: sessionID).map({ $0 == runID }) ?? true,
              unresolvedRunID(for: sessionID).map({ $0 == runID }) ?? true,
              wasUserReleased(sessionID: sessionID, runID: runID) == false else { return false }
        let proofKey = historySettlementStorageKey(sessionID: sessionID, runID: runID)
        if let proof, let existing = currentHistorySettlements()[proofKey], existing != proof {
            return false
        }
        if let proof {
            var proofs = currentHistorySettlements()
            proofs[proofKey] = proof
            guard persistHistorySettlements(proofs) else { persistenceFailed = true; return false }
        }
        var records = currentHistorySettled()
        var settled = records[sessionID] ?? []
        if !settled.contains(runID) { settled.append(runID) }
        records[sessionID] = Array(settled.suffix(32))
        if let defaults {
            defaults.set(records, forKey: historySettledKey)
            guard (defaults.dictionary(forKey: historySettledKey) as? [String: [String]] ?? [:]) == records
            else { persistenceFailed = true; return false }
        } else { historySettled = records }
        if unresolvedRunID(for: sessionID) == runID,
           !clearUnresolved(runID: runID, sessionID: sessionID) { return false }
        if self.runID(for: sessionID) == runID { finish(runID: runID) }
        return !persistenceFailed
    }

    func canReleaseMissingRun(sessionID: String, runID: String) -> Bool {
        guard isValid, !persistenceFailed, !runID.isEmpty,
              self.runID(for: sessionID).map({ $0 == runID }) ?? true else { return false }
        let missing = unresolvedRunID(for: sessionID)
        guard missing == nil || missing == runID else { return false }
        return missing == runID || wasUserReleased(sessionID: sessionID, runID: runID)
    }

    @discardableResult
    func releaseMissingRun(sessionID: String, runID: String) -> Bool {
        guard canReleaseMissingRun(sessionID: sessionID, runID: runID) else { return false }
        var records = currentUserReleased()
        var released = records[sessionID] ?? []
        if !released.contains(runID) { released.append(runID) }
        records[sessionID] = Array(released.suffix(32))
        if let defaults {
            defaults.set(records, forKey: userReleasedKey)
            guard (defaults.dictionary(forKey: userReleasedKey) as? [String: [String]] ?? [:]) == records
            else { return false }
        } else { userReleased = records }
        if unresolvedRunID(for: sessionID) == runID,
           !clearUnresolved(runID: runID, sessionID: sessionID) { return false }
        if self.runID(for: sessionID) == runID { finish(runID: runID) }
        return !persistenceFailed
    }

    @discardableResult
    func recordTerminal(runID: String, sessionID: String, outcome: RunTerminalStatus,
                        output: String? = nil) -> Bool {
        guard isValid, !wasUserReleased(sessionID: sessionID, runID: runID),
              current()[sessionID].map({ $0 == runID }) ?? true,
              unresolvedRunID(for: sessionID).map({ $0 == runID }) ?? true else { return false }
        var records = currentTerminals()
        if let old = records[sessionID] {
            if old.runID == runID {
                guard old.outcome == outcome else { return false }
            } else {
                guard current()[sessionID] == runID ||
                      unresolvedRunID(for: sessionID) == runID else { return false }
            }
        }
        let previousOutput = terminalOutput(sessionID: sessionID, runID: runID)
        let keptOutput = previousOutput ?? ((output?.isEmpty ?? true) ? nil : output)
        records[sessionID] = TerminalReceipt(runID: runID, outcome: outcome,
                                            output: keptOutput)
        guard persistTerminals(records) else { persistenceFailed = true; return false }
        if unresolvedRunID(for: sessionID) == runID,
           !clearUnresolved(runID: runID, sessionID: sessionID) { return false }
        finish(runID: runID)
        return !persistenceFailed
    }

    func settledRunID(sessionID: String) -> String? {
        guard isValid, current()[sessionID] == nil, unresolvedRunID(for: sessionID) == nil,
              let receipt = currentTerminals()[sessionID] else { return nil }
        return receipt.runID
    }

    func terminalOutput(sessionID: String, runID: String) -> String? {
        guard isValid, let receipt = currentTerminals()[sessionID], receipt.runID == runID else { return nil }
        if let store = outputStore(sessionID: sessionID),
           let text = store.loadGatewayOutput(runID: runID).value { return text }
        return receipt.output.flatMap { $0.isEmpty ? nil : $0 }
    }

    func retireTerminalOutput(sessionID: String, runID: String) {
        guard isValid, currentTerminals()[sessionID]?.runID == runID,
              let store = outputStore(sessionID: sessionID) else { return }
        _ = store.removeGatewayOutput(runID: runID)
    }

    func discardTerminal(sessionID: String) {
        var records = currentTerminals()
        guard records.removeValue(forKey: sessionID) != nil else { return }
        if !persistTerminals(records) { persistenceFailed = true }
    }

    func unresolvedRunID(for sessionID: String) -> String? {
        guard isValid else { return nil }
        if persistenceFailed { return unresolved[sessionID] }
        if let defaults {
            return (defaults.dictionary(forKey: unresolvedKey) as? [String: String])?[sessionID]
        }
        return unresolved[sessionID]
    }

    @discardableResult
    func clearUnresolved(runID: String, sessionID: String) -> Bool {
        guard isValid, unresolvedRunID(for: sessionID) == runID else { return false }
        var next = defaults?.dictionary(forKey: unresolvedKey) as? [String: String] ?? unresolved
        next.removeValue(forKey: sessionID)
        if let defaults {
            defaults.set(next, forKey: unresolvedKey)
            guard (defaults.dictionary(forKey: unresolvedKey) as? [String: String] ?? [:]) == next
            else { persistenceFailed = true; return false }
        }
        unresolved = next
        return true
    }

    @discardableResult
    func markUnresolved(runID: String, sessionID: String) -> Bool {
        guard isValid, current()[sessionID] == runID else { return false }
        var next = defaults?.dictionary(forKey: unresolvedKey) as? [String: String] ?? unresolved
        next[sessionID] = runID
        if let defaults {
            defaults.set(next, forKey: unresolvedKey)
            guard (defaults.dictionary(forKey: unresolvedKey) as? [String: String]) == next
            else { persistenceFailed = true; return false }
        }
        unresolved = next
        let remaining = current().filter { !($0.key == sessionID && $0.value == runID) }
        values = remaining
        persistenceFailed = !persist(remaining)
        return !persistenceFailed
    }

    func runIDs(for sessionIDs: [String]) -> [String: String] {
        let snapshot = current()
        var found: [String: String] = [:]
        for sessionID in sessionIDs {
            if let runID = snapshot[sessionID] { found[sessionID] = runID }
        }
        return found
    }

    func restoreAcceptedRunIdentity(sessionID: String, runID: String) {
        guard isValid, !persistenceFailed, !runID.isEmpty,
              current()[sessionID] == nil,
              unresolvedRunID(for: sessionID) == nil,
              !wasUserReleased(sessionID: sessionID, runID: runID),
              !wasHistorySettled(sessionID: sessionID, runID: runID) else { return }
        if let terminal = currentTerminals()[sessionID] {
            guard terminal.runID != runID else { return }
            discardTerminal(sessionID: sessionID)
            guard !persistenceFailed else { return }
        }
        remember(runID: runID, sessionID: sessionID)
    }

    func remember(runID: String, sessionID: String) {
        guard isValid else { noteRetired(); return }
        if unresolvedRunID(for: sessionID) == runID ||
            wasUserReleased(sessionID: sessionID, runID: runID) ||
            wasHistorySettled(sessionID: sessionID, runID: runID) { return }
        discardTerminal(sessionID: sessionID)
        values = current()
        values[sessionID] = runID
        persistenceFailed = !persist(values)
        if !persistenceFailed, unresolvedRunID(for: sessionID) != nil {
            unresolved.removeValue(forKey: sessionID)
            if let defaults {
                var next = defaults.dictionary(forKey: unresolvedKey) as? [String: String] ?? [:]
                next.removeValue(forKey: sessionID)
                defaults.set(next, forKey: unresolvedKey)
            }
        }
    }

    func finish(runID: String) {
        guard isValid else { noteRetired(); return }
        values = current().filter { $0.value != runID }
        persistenceFailed = !persist(values)
    }

    private static func diagnose(_ message: String) {
        _ = try? FileHandle.standardError.write(contentsOf: Data(("[HermesNative][gateway-run] " + message + "\n").utf8))
    }

    static func removeAll(instanceID: String, accountScope: String? = nil,
                          defaults: UserDefaults = .standard) {
        let prefix = "HermesNative.gatewayRuns.v1." + instanceID + "|"
        let generationPrefix = "HermesNative.gatewayRunGeneration.v1." + instanceID + "|"
        if let accountScope {
            defaults.removeObject(forKey: prefix + accountScope)
            defaults.removeObject(forKey: prefix + accountScope + ".unresolved")
            defaults.removeObject(forKey: prefix + accountScope + ".terminals")
            defaults.removeObject(forKey: prefix + accountScope + ".userReleased")
            defaults.removeObject(forKey: prefix + accountScope + ".historySettled")
            defaults.removeObject(forKey: prefix + accountScope + ".historySettlements")
            defaults.set(UUID().uuidString, forKey: generationPrefix + accountScope)
        } else {
            let keys = defaults.dictionaryRepresentation().keys
            let suffixes = [".historySettlements", ".historySettled", ".userReleased",
                            ".unresolved", ".terminals"]
            let accounts = Set(keys.compactMap { key -> String? in
                guard let account = ScopedKey.tupleSuffix(
                    key, prefixes: [prefix, generationPrefix], suffixes: suffixes),
                    !account.isEmpty else { return nil }
                return account
            })
            for account in accounts {
                defaults.removeObject(forKey: prefix + account)
                defaults.removeObject(forKey: prefix + account + ".unresolved")
                defaults.removeObject(forKey: prefix + account + ".terminals")
                defaults.removeObject(forKey: prefix + account + ".userReleased")
                defaults.removeObject(forKey: prefix + account + ".historySettled")
                defaults.removeObject(forKey: prefix + account + ".historySettlements")
                defaults.set(UUID().uuidString, forKey: generationPrefix + account)
            }
        }
    }
}
