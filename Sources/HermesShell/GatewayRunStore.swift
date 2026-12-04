import Foundation

@MainActor
final class GatewayRunStore {
    private struct TerminalReceipt: Codable, Equatable {
        let runID: String
        let outcome: RunTerminalStatus
        var output: String? = nil
    }

    private let defaults: UserDefaults?
    private let key: String
    private let generationKey: String
    private let unresolvedKey: String
    private let terminalKey: String
    private let userReleasedKey: String
    private let historySettledKey: String
    private let protectedOutputScope: (instance: String, account: String, root: URL)?
    private let generation: String
    private var values: [String: String]
    private var unresolved: [String: String]
    private var terminalReceipts: [String: TerminalReceipt] = [:]
    private var userReleased: [String: [String]] = [:]
    private var historySettled: [String: [String]] = [:]
    private var contentSettlements: [String: HistoryContentSettlement] = [:]
    private var didDiagnoseRetired = false
    private(set) var persistenceFailed = false

    init(scope: String?, defaults: UserDefaults = .standard, protectedOutputRoot: URL? = nil) {
        self.defaults = scope == nil ? nil : defaults
        if let root = protectedOutputRoot, let scope, let separator = scope.lastIndex(of: "|") {
            protectedOutputScope = (String(scope[..<separator]),
                String(scope[scope.index(after: separator)...]), root)
        } else {
            protectedOutputScope = nil
        }
        let suffix = scope ?? "ephemeral"
        key = "HermesNative.gatewayRuns.v1." + suffix
        generationKey = "HermesNative.gatewayRunGeneration.v1." + suffix
        unresolvedKey = key + ".unresolved"
        terminalKey = key + ".terminals"
        userReleasedKey = key + ".userReleased"
        historySettledKey = key + ".historySettled"
        generation = defaults.string(forKey: generationKey) ?? UUID().uuidString
        if scope != nil { defaults.set(generation, forKey: generationKey) }
        let current = Self.dictionary(defaults, key: key)
        values = scope == nil ? [:] : current ?? [:]
        unresolved = scope == nil ? [:] : Self.dictionary(defaults, key: unresolvedKey) ?? [:]
        if protectedOutputScope != nil {
            let legacy = currentTerminals()
            if legacy.values.contains(where: { $0.output != nil }) && !persistTerminals(legacy) {
                persistenceFailed = true
            }
        }
    }

    private var isValid: Bool {
        defaults == nil || defaults?.string(forKey: generationKey) == generation
    }

    private var settlementKey: String { key + ".historySettlements" }

    private static func dictionary<T>(_ defaults: UserDefaults?, key: String) -> [String: T]? {
        defaults?.dictionary(forKey: key) as? [String: T]
    }

    private static func data<T: Decodable>(_ defaults: UserDefaults?, key: String, as: T.Type) -> T? {
        guard let data = defaults?.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func store<T: Equatable>(_ value: T, key: String) -> Bool {
        guard let defaults else { return true }
        defaults.set(value, forKey: key)
        return defaults.object(forKey: key) as? T == value
    }

    private func outputStore(sessionID: String) -> LocalDataFileStore? {
        guard let scope = protectedOutputScope else { return nil }
        return LocalDataFileStore(instanceID: scope.instance, accountScope: scope.account,
                                  sessionID: sessionID, rootDirectory: scope.root)
    }

    private func current() -> [String: String] {
        guard isValid else {
            noteRetired()
            return [:]
        }
        if persistenceFailed { return values }
        if let defaults { return Self.dictionary(defaults, key: key) ?? [:] }
        return values
    }

    private func noteRetired() {
        guard !didDiagnoseRetired else { return }
        didDiagnoseRetired = true
        Self.diagnose("run records unavailable: generation rotated, this scope instance is retired")
    }

    private func persist(_ values: [String: String]) -> Bool {
        store(values, key: key)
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
        return Self.data(defaults, key: terminalKey, as: [String: TerminalReceipt].self) ?? [:]
    }

    private func persistTerminals(_ records: [String: TerminalReceipt]) -> Bool {
        guard isValid else { return false }
        guard let defaults else {
            terminalReceipts = records
            return true
        }
        var metadata = records
        if protectedOutputScope != nil {
            for (sessionID, receipt) in records {
                if let text = receipt.output, !text.isEmpty {
                    guard let output = outputStore(sessionID: sessionID),
                          output.saveGatewayOutput(runID: receipt.runID, text: text).succeeded else {
                        return false
                    }
                }
                metadata[sessionID]?.output = nil
            }
        }
        guard let data = try? JSONEncoder().encode(metadata) else { return false }
        return store(data, key: terminalKey)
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
        isValid ? Self.dictionary(defaults, key: userReleasedKey) ?? userReleased : [:]
    }

    private func currentHistorySettled() -> [String: [String]] {
        isValid ? Self.dictionary(defaults, key: historySettledKey) ?? historySettled : [:]
    }

    private func appendingRun(_ runID: String, to records: [String: [String]],
                              sessionID: String) -> [String: [String]] {
        var records = records
        var runs = records[sessionID] ?? []
        if !runs.contains(runID) { runs.append(runID) }
        records[sessionID] = Array(runs.suffix(32))
        return records
    }

    private func persistRunSets(_ records: [String: [String]], key: String,
                                markFailure: Bool) -> Bool {
        guard store(records, key: key) else {
            if markFailure { persistenceFailed = true }
            return false
        }
        return true
    }

    func wasUserReleased(sessionID: String, runID: String) -> Bool {
        currentUserReleased()[sessionID]?.contains(runID) == true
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

    private func currentHistorySettlements() -> [String: HistoryContentSettlement] {
        guard isValid else { return [:] }
        guard let defaults else { return contentSettlements }
        return Self.data(defaults, key: settlementKey, as: [String: HistoryContentSettlement].self) ?? [:]
    }

    private func persistHistorySettlements(_ records: [String: HistoryContentSettlement]) -> Bool {
        guard isValid, let data = try? JSONEncoder().encode(records) else { return false }
        guard let defaults else {
            contentSettlements = records
            return true
        }
        return store(data, key: settlementKey)
    }

    private func settlementKey(sessionID: String, runID: String) -> String {
        "\(sessionID.utf8.count):\(sessionID)\(runID.utf8.count):\(runID)"
    }

    func historySettlement(sessionID: String, runID: String) -> HistoryContentSettlement? {
        guard self.runID(for: sessionID) == runID ||
                unresolvedRunID(for: sessionID) == runID ||
                wasHistorySettled(sessionID: sessionID, runID: runID) else { return nil }
        return currentHistorySettlements()[settlementKey(sessionID: sessionID, runID: runID)]
    }

    func restoreHistorySettlement(_ proof: HistoryContentSettlement,
                                  sessionID: String, runID: String) -> Bool {
        guard isValid, !runID.isEmpty,
              !wasUserReleased(sessionID: sessionID, runID: runID) else { return false }
        if let existing = historySettlement(sessionID: sessionID, runID: runID) {
            guard existing == proof else { return false }
            return settleHistoryContent(sessionID: sessionID, runID: runID)
        }
        var records = currentHistorySettlements()
        records[settlementKey(sessionID: sessionID, runID: runID)] = proof
        guard persistHistorySettlements(records) else {
            persistenceFailed = true
            return false
        }
        return settleHistoryContent(sessionID: sessionID, runID: runID)
    }

    @discardableResult
    func settleHistoryContent(sessionID: String, runID: String,
                              proof: HistoryContentSettlement? = nil) -> Bool {
        guard isValid, !persistenceFailed, !runID.isEmpty,
              self.runID(for: sessionID).map { $0 == runID } ?? true,
              unresolvedRunID(for: sessionID).map { $0 == runID } ?? true,
              !wasUserReleased(sessionID: sessionID, runID: runID) else { return false }
        if let proof {
            let key = settlementKey(sessionID: sessionID, runID: runID)
            var proofs = currentHistorySettlements()
            if let existing = proofs[key], existing != proof { return false }
            proofs[key] = proof
            guard persistHistorySettlements(proofs) else {
                persistenceFailed = true
                return false
            }
        }
        let records = appendingRun(runID, to: currentHistorySettled(), sessionID: sessionID)
        if defaults == nil { historySettled = records }
        guard persistRunSets(records, key: historySettledKey, markFailure: true) else { return false }
        return finishTrackedRun(sessionID: sessionID, runID: runID)
    }

    func canReleaseMissingRun(sessionID: String, runID: String) -> Bool {
        guard isValid, !persistenceFailed, !runID.isEmpty,
              self.runID(for: sessionID).map { $0 == runID } ?? true else { return false }
        let missing = unresolvedRunID(for: sessionID)
        guard missing == nil || missing == runID else { return false }
        return missing == runID || wasUserReleased(sessionID: sessionID, runID: runID)
    }

    @discardableResult
    func releaseMissingRun(sessionID: String, runID: String) -> Bool {
        guard canReleaseMissingRun(sessionID: sessionID, runID: runID) else { return false }
        let records = appendingRun(runID, to: currentUserReleased(), sessionID: sessionID)
        if defaults == nil { userReleased = records }
        guard persistRunSets(records, key: userReleasedKey, markFailure: false) else { return false }
        return finishTrackedRun(sessionID: sessionID, runID: runID)
    }

    private func finishTrackedRun(sessionID: String, runID: String) -> Bool {
        if unresolvedRunID(for: sessionID) == runID,
           !clearUnresolved(runID: runID, sessionID: sessionID) { return false }
        if self.runID(for: sessionID) == runID { finish(runID: runID) }
        return !persistenceFailed
    }

    @discardableResult
    func recordTerminal(runID: String, sessionID: String, outcome: RunTerminalStatus,
                        output: String? = nil) -> Bool {
        guard isValid, !wasUserReleased(sessionID: sessionID, runID: runID),
              current()[sessionID].map { $0 == runID } ?? true,
              unresolvedRunID(for: sessionID).map { $0 == runID } ?? true else { return false }
        var records = currentTerminals()
        if let old = records[sessionID] {
            if old.runID == runID {
                guard old.outcome == outcome else { return false }
            } else if current()[sessionID] != runID && unresolvedRunID(for: sessionID) != runID {
                return false
            }
        }
        let keptOutput = terminalOutput(sessionID: sessionID, runID: runID)
            ?? ((output?.isEmpty ?? true) ? nil : output)
        records[sessionID] = TerminalReceipt(runID: runID, outcome: outcome, output: keptOutput)
        guard persistTerminals(records) else {
            persistenceFailed = true
            return false
        }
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
        guard isValid, let receipt = currentTerminals()[sessionID], receipt.runID == runID else {
            return nil
        }
        if let output = outputStore(sessionID: sessionID),
           let text = output.loadGatewayOutput(runID: runID).value { return text }
        return receipt.output.flatMap { $0.isEmpty ? nil : $0 }
    }

    func retireTerminalOutput(sessionID: String, runID: String) {
        guard isValid, currentTerminals()[sessionID]?.runID == runID,
              let output = outputStore(sessionID: sessionID) else { return }
        _ = output.removeGatewayOutput(runID: runID)
    }

    func discardTerminal(sessionID: String) {
        var records = currentTerminals()
        guard records.removeValue(forKey: sessionID) != nil else { return }
        if !persistTerminals(records) { persistenceFailed = true }
    }

    func unresolvedRunID(for sessionID: String) -> String? {
        guard isValid else { return nil }
        if persistenceFailed { return unresolved[sessionID] }
        return Self.dictionary(defaults, key: unresolvedKey)?[sessionID] ?? unresolved[sessionID]
    }

    @discardableResult
    func clearUnresolved(runID: String, sessionID: String) -> Bool {
        guard isValid, unresolvedRunID(for: sessionID) == runID else { return false }
        var next = Self.dictionary(defaults, key: unresolvedKey) ?? unresolved
        next.removeValue(forKey: sessionID)
        return persistUnresolved(next, updateMemory: false)
    }

    @discardableResult
    func markUnresolved(runID: String, sessionID: String) -> Bool {
        guard isValid, current()[sessionID] == runID else { return false }
        var next = Self.dictionary(defaults, key: unresolvedKey) ?? unresolved
        next[sessionID] = runID
        guard persistUnresolved(next, updateMemory: true) else { return false }
        values = current().filter { !($0.key == sessionID && $0.value == runID) }
        persistenceFailed = !persist(values)
        return !persistenceFailed
    }

    private func persistUnresolved(_ next: [String: String], updateMemory: Bool) -> Bool {
        guard defaults != nil else {
            unresolved = next
            return true
        }
        guard store(next, key: unresolvedKey) else {
            persistenceFailed = true
            return false
        }
        if updateMemory { unresolved = next }
        return true
    }

    func runIDs(for sessionIDs: [String]) -> [String: String] {
        let snapshot = current()
        return sessionIDs.reduce(into: [:]) { result, id in
            if let runID = snapshot[id] { result[id] = runID }
        }
    }

    func restoreAcceptedRunIdentity(sessionID: String, runID: String) {
        guard isValid, !persistenceFailed, !runID.isEmpty,
              current()[sessionID] == nil, unresolvedRunID(for: sessionID) == nil,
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
        guard isValid else {
            noteRetired()
            return
        }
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
                var next = Self.dictionary(defaults, key: unresolvedKey) ?? [:]
                next.removeValue(forKey: sessionID)
                defaults.set(next, forKey: unresolvedKey)
            }
        }
    }

    func finish(runID: String) {
        guard isValid else {
            noteRetired()
            return
        }
        values = current().filter { $0.value != runID }
        persistenceFailed = !persist(values)
    }

    private static func diagnose(_ message: String) {
        _ = try? FileHandle.standardError.write(
            contentsOf: Data(("[HermesNative][gateway-run] " + message + "\n").utf8))
    }

    static func removeAll(instanceID: String, accountScope: String? = nil,
                          defaults: UserDefaults = .standard) {
        let prefix = "HermesNative.gatewayRuns.v1." + instanceID + "|"
        let generationPrefix = "HermesNative.gatewayRunGeneration.v1." + instanceID + "|"
        func remove(account: String) {
            for suffix in ["", ".unresolved", ".terminals", ".userReleased",
                           ".historySettled", ".historySettlements"] {
                defaults.removeObject(forKey: prefix + account + suffix)
            }
            defaults.set(UUID().uuidString, forKey: generationPrefix + account)
        }
        if let accountScope {
            remove(account: accountScope)
            return
        }
        let suffixes = [".historySettlements", ".historySettled", ".userReleased",
                        ".unresolved", ".terminals"]
        let accounts = Set(defaults.dictionaryRepresentation().keys.compactMap { key in
            ScopedKey.tupleSuffix(key, prefixes: [prefix, generationPrefix], suffixes: suffixes)
                .flatMap { $0.isEmpty ? nil : $0 }
        })
        for account in accounts { remove(account: account) }
    }
}
