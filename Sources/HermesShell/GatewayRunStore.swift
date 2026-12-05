import Foundation

/// Durable execution records for Gateway Runs.
///
/// A session may own more than one Run at a time. The server can accept a
/// keyed message while an older Run is still finishing, and an older Run can
/// become unresolved without making the whole session unusable. Every record
/// therefore carries its own Run identity, submission key and lifecycle.
@MainActor
final class GatewayRunStore {
    private struct RunRecord: Codable, Equatable {
        let runID: String
        let sessionID: String
        var submissionKey: String?
        var queued = false
        var unresolved = false
        var superseded = false
        var released = false
        var historySettled = false
        var terminal: RunTerminalStatus?
        var output: String?
        var settlement: HistoryContentSettlement?
        var order: UInt64
        /// New keyed admissions are durable evidence, but they are not the
        /// stream owner until the current foreground Run finishes. Optional
        /// keeps records written by build270 readable.
        var foreground: Bool?

        var isLive: Bool {
            !queued && !unresolved && !released && !historySettled && terminal == nil
        }

        var isForegroundLive: Bool {
            guard isLive else { return false }
            // Older records had one active Run and no role field.
            return foreground ?? !queued
        }

        var isOpen: Bool {
            !released && !historySettled && terminal == nil
        }
    }

    private struct LegacyTerminal: Codable, Equatable {
        let runID: String
        let outcome: RunTerminalStatus
        var output: String?
    }

    private let defaults: UserDefaults?
    private let key: String
    private let recordsKey: String
    private let migrationKey: String
    private let generationKey: String
    private let terminalKey: String
    private let unresolvedKey: String
    private let userReleasedKey: String
    private let historySettledKey: String
    private let settlementKeyName: String
    private let protectedOutputScope: (instance: String, account: String, root: URL)?
    private let generation: String
    private var ephemeralRecords: [String: [RunRecord]] = [:]
    private var didDiagnoseRetired = false
    private(set) var persistenceFailed = false

    init(scope: String?, defaults: UserDefaults = .standard,
         protectedOutputRoot: URL? = nil) {
        let persistentDefaults = scope == nil ? nil : defaults
        self.defaults = persistentDefaults
        if let root = protectedOutputRoot, let scope,
           let separator = scope.lastIndex(of: "|") {
            protectedOutputScope = (
                String(scope[..<separator]),
                String(scope[scope.index(after: separator)...]),
                root
            )
        } else {
            protectedOutputScope = nil
        }
        let suffix = scope ?? "ephemeral"
        key = "HermesNative.gatewayRuns.v1." + suffix
        recordsKey = key + ".records"
        migrationKey = recordsKey + ".migrated"
        generationKey = "HermesNative.gatewayRunGeneration.v1." + suffix
        terminalKey = key + ".terminals"
        unresolvedKey = key + ".unresolved"
        userReleasedKey = key + ".userReleased"
        historySettledKey = key + ".historySettled"
        settlementKeyName = key + ".historySettlements"
        generation = persistentDefaults?.string(forKey: generationKey) ?? UUID().uuidString
        persistentDefaults?.set(generation, forKey: generationKey)
        if persistentDefaults == nil {
            ephemeralRecords = [:]
        } else if !persistentDefaults!.bool(forKey: migrationKey),
                  loadRecords().isEmpty {
            let migrated = migrateLegacyRecords()
            if !migrated.isEmpty, persistRecords(migrated) {
                persistentDefaults!.set(true, forKey: migrationKey)
            } else if migrated.isEmpty {
                persistentDefaults!.set(true, forKey: migrationKey)
            } else {
                persistenceFailed = true
            }
        } else if !persistentDefaults!.bool(forKey: migrationKey) {
            persistentDefaults!.set(true, forKey: migrationKey)
        }
        if protectedOutputScope != nil {
            let records = loadRecords()
            let containsInlineOutput = records.values.contains { rows in
                rows.contains { $0.output?.isEmpty == false }
            }
            if containsInlineOutput, !persistRecords(records) {
                persistenceFailed = true
            }
        }
    }

    private var isValid: Bool {
        defaults == nil || defaults?.string(forKey: generationKey) == generation
    }

    private func noteRetired() {
        guard !didDiagnoseRetired else { return }
        didDiagnoseRetired = true
        Self.diagnose("run records unavailable: generation rotated, this scope instance is retired")
    }

    private func decode<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = defaults?.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func store<T: Equatable>(_ value: T, key: String) -> Bool {
        guard let defaults else { return true }
        defaults.set(value, forKey: key)
        return defaults.object(forKey: key) as? T == value
    }

    private func loadRecords() -> [String: [RunRecord]] {
        guard isValid else {
            noteRetired()
            return [:]
        }
        guard defaults != nil else { return ephemeralRecords }
        guard let records = decode([String: [RunRecord]].self, key: recordsKey) else {
            return [:]
        }
        return records.mapValues { rows in
            rows.sorted { $0.order < $1.order }
        }
    }

    private func nextOrder(in records: [String: [RunRecord]]) -> UInt64 {
        (records.values.flatMap { $0 }.map(\.order).max() ?? 0) &+ 1
    }

    private func outputStore(sessionID: String) -> LocalDataFileStore? {
        guard let scope = protectedOutputScope else { return nil }
        return LocalDataFileStore(
            instanceID: scope.instance,
            accountScope: scope.account,
            sessionID: sessionID,
            rootDirectory: scope.root
        )
    }

    private func persistRecordOutputs(_ records: [String: [RunRecord]]) -> Bool {
        guard protectedOutputScope != nil else { return true }
        for rows in records.values {
            for record in rows {
                guard let text = record.output, !text.isEmpty else { continue }
                guard let output = outputStore(sessionID: record.sessionID),
                      output.saveGatewayOutput(runID: record.runID, text: text).succeeded else {
                    return false
                }
            }
        }
        return true
    }

    private func metadata(_ records: [String: [RunRecord]]) -> [String: [RunRecord]] {
        records.mapValues { rows in
            rows.map { record in
                var record = record
                if protectedOutputScope != nil { record.output = nil }
                return record
            }
        }
    }

    private func persistRecords(_ records: [String: [RunRecord]]) -> Bool {
        guard isValid else {
            noteRetired()
            return false
        }
        guard persistRecordOutputs(records) else {
            persistenceFailed = true
            return false
        }
        guard defaults != nil else {
            ephemeralRecords = records
            return true
        }
        guard let data = try? JSONEncoder().encode(metadata(records)),
              store(data, key: recordsKey) else {
            persistenceFailed = true
            return false
        }
        mirrorLegacyTerminals(records)
        return true
    }

    private func mirrorLegacyTerminals(_ records: [String: [RunRecord]]) {
        guard let defaults else { return }
        var terminals: [String: LegacyTerminal] = [:]
        for (sessionID, rows) in records {
            if let record = rows.last(where: { $0.terminal != nil }) {
                terminals[sessionID] = LegacyTerminal(
                    runID: record.runID,
                    outcome: record.terminal!,
                    output: protectedOutputScope == nil ? record.output : nil
                )
            }
        }
        if let data = try? JSONEncoder().encode(terminals) {
            defaults.set(data, forKey: terminalKey)
        }
    }

    private func migrateLegacyRecords() -> [String: [RunRecord]] {
        guard let defaults else { return [:] }
        let current = (defaults.dictionary(forKey: key) as? [String: String]) ?? [:]
        let unresolved = (defaults.dictionary(forKey: unresolvedKey) as? [String: String]) ?? [:]
        let terminals = decode([String: LegacyTerminal].self, key: terminalKey) ?? [:]
        let released = (defaults.dictionary(forKey: userReleasedKey) as? [String: [String]]) ?? [:]
        let settled = (defaults.dictionary(forKey: historySettledKey) as? [String: [String]]) ?? [:]
        let settlements = decode([String: HistoryContentSettlement].self, key: settlementKeyName) ?? [:]
        let sessionIDs = Set(current.keys)
            .union(unresolved.keys)
            .union(terminals.keys)
            .union(released.keys)
            .union(settled.keys)
        var records: [String: [RunRecord]] = [:]
        var order: UInt64 = 0
        for sessionID in sessionIDs.sorted() {
            var runIDs = Set<String>()
            if let runID = current[sessionID], !runID.isEmpty { runIDs.insert(runID) }
            if let runID = unresolved[sessionID], !runID.isEmpty { runIDs.insert(runID) }
            if let runID = terminals[sessionID]?.runID, !runID.isEmpty { runIDs.insert(runID) }
            for runID in runIDs.sorted() {
                order &+= 1
                var record = RunRecord(
                    runID: runID,
                    sessionID: sessionID,
                    order: order,
                    foreground: current[sessionID] == runID
                        && unresolved[sessionID] != runID
                )
                record.unresolved = unresolved[sessionID] == runID
                record.released = released[sessionID]?.contains(runID) == true
                record.historySettled = settled[sessionID]?.contains(runID) == true
                if let terminal = terminals[sessionID], terminal.runID == runID {
                    record.terminal = terminal.outcome
                    record.output = terminal.output
                }
                record.settlement = settlements[
                    settlementKey(sessionID: sessionID, runID: runID)
                ]
                records[sessionID, default: []].append(record)
            }
            records[sessionID]?.sort { $0.order < $1.order }
        }
        return records
    }

    private func currentRecord(in rows: [RunRecord]) -> RunRecord? {
        if let live = rows.last(where: { $0.isForegroundLive }) { return live }
        // A keyed Run admitted behind a previously live Run has no foreground
        // role until that predecessor ends. Once it does, this record is the
        // next current Run even though it was never marked `queued`.
        if let live = rows.last(where: { $0.isLive }) { return live }
        return rows.last { record in
            record.queued && !record.released && !record.historySettled
                && record.terminal == nil && !record.unresolved
        }
    }

    private func unresolvedRecord(in rows: [RunRecord]) -> RunRecord? {
        rows.last { $0.unresolved && !$0.superseded && $0.isOpen }
    }

    private func mutate(
        sessionID: String,
        _ body: (inout [RunRecord], inout UInt64) -> Bool
    ) -> Bool {
        guard isValid else {
            noteRetired()
            return false
        }
        var records = loadRecords()
        var rows = records[sessionID] ?? []
        var order = nextOrder(in: records)
        guard body(&rows, &order) else { return false }
        records[sessionID] = rows.sorted { $0.order < $1.order }
        return persistRecords(records)
    }

    func runID(for sessionID: String) -> String? {
        currentRecord(in: loadRecords()[sessionID] ?? [])?.runID
    }

    func unresolvedRunID(for sessionID: String) -> String? {
        unresolvedRecord(in: loadRecords()[sessionID] ?? [])?.runID
    }

    func runIDs(for sessionIDs: [String]) -> [String: String] {
        let records = loadRecords()
        return sessionIDs.reduce(into: [:]) { result, sessionID in
            if let runID = currentRecord(in: records[sessionID] ?? [])?.runID {
                result[sessionID] = runID
            }
        }
    }

    func sessionID(owning runID: String) -> String? {
        let matches = loadRecords().filter { _, rows in
            rows.contains { $0.runID == runID }
        }.keys
        return matches.count == 1 ? matches.first : nil
    }

    func ownsUnknownResolutionCandidate(sessionID: String, runID: String) -> Bool {
        guard isValid, !persistenceFailed,
              let rows = loadRecords()[sessionID],
              let record = rows.first(where: { $0.runID == runID }) else {
            return false
        }
        return record.isOpen && (
            currentRecord(in: rows)?.runID == runID
                || unresolvedRecord(in: rows)?.runID == runID
        )
    }

    private enum Registration {
        case foreground
        case queued
        case receipt
    }

    func remember(runID: String, sessionID: String, submissionKey: String? = nil) {
        register(.foreground, runID: runID, sessionID: sessionID,
                 submissionKey: submissionKey)
    }

    func rememberQueued(runID: String, sessionID: String,
                        submissionKey: String? = nil) {
        register(.queued, runID: runID, sessionID: sessionID,
                 submissionKey: submissionKey)
    }

    func restoreAcceptedRunIdentity(sessionID: String, runID: String,
                                    submissionKey: String? = nil) {
        register(.receipt, runID: runID, sessionID: sessionID,
                 submissionKey: submissionKey)
    }

    private func register(_ mode: Registration, runID: String,
                          sessionID: String, submissionKey: String?) {
        guard !runID.isEmpty,
              !owns(runID: runID, outside: sessionID) else { return }
        _ = mutate(sessionID: sessionID) { rows, order in
            guard !submissionKeyConflicts(
                submissionKey,
                runID: runID,
                in: rows
            ) else { return false }
            let otherForeground = rows.contains {
                $0.runID != runID && $0.isForegroundLive
            }
            // A keyed POST may be admitted while an older Run still owns the
            // stream. Retain both records, but keep one foreground owner.
            if mode == .foreground && otherForeground {
                return false
            }
            if let index = rows.firstIndex(where: { $0.runID == runID }) {
                let record = rows[index]
                guard !record.released, !record.historySettled else {
                    return false
                }
                if mode != .foreground,
                   record.unresolved || record.superseded {
                    return false
                }
                rows[index].queued = mode == .queued && !record.isLive
                if mode == .foreground {
                    rows[index].queued = false
                    rows[index].unresolved = false
                    rows[index].superseded = false
                    supersedeOlderUnresolved(rows: &rows, keeping: runID)
                }
                rows[index].foreground = mode == .foreground
                    || (mode == .receipt && !otherForeground)
                if let submissionKey {
                    rows[index].submissionKey = submissionKey
                }
                if mode != .queued || rows[index].foreground == true {
                    rows[index].order = order
                }
                return true
            }
            rows.append(RunRecord(
                runID: runID,
                sessionID: sessionID,
                submissionKey: submissionKey,
                queued: mode == .queued,
                order: order,
                foreground: mode == .foreground
                    || (mode == .receipt && !otherForeground)
            ))
            if mode == .foreground {
                supersedeOlderUnresolved(rows: &rows, keeping: runID)
            }
            return true
        }
    }

    /// Promotes a durably admitted Run only after the prior foreground owner
    /// has ended. This prevents a queued receipt from displacing a live SSE
    /// subscription while still allowing the server FIFO to run it next.
    @discardableResult
    func promoteAdmittedRun(sessionID: String, runID: String) -> Bool {
        guard isValid, !persistenceFailed else { return false }
        return mutate(sessionID: sessionID) { rows, order in
            guard let index = rows.firstIndex(where: {
                $0.runID == runID && !$0.released && !$0.historySettled
                    && $0.terminal == nil && !$0.unresolved
            }) else { return false }
            guard !rows.contains(where: {
                $0.runID != runID && $0.isForegroundLive
            }) else { return false }
            rows[index].queued = false
            rows[index].foreground = true
            rows[index].order = order
            return true
        }
    }

    private func supersedeOlderUnresolved(rows: inout [RunRecord],
                                          keeping runID: String) {
        for index in rows.indices where
            rows[index].runID != runID && rows[index].unresolved {
            rows[index].superseded = true
        }
    }

    private func submissionKeyConflicts(_ key: String?, runID: String,
                                        in rows: [RunRecord]) -> Bool {
        guard let key, !key.isEmpty else { return false }
        return rows.contains {
            $0.runID != runID && $0.submissionKey == key
        }
    }

    private func owns(runID: String, outside sessionID: String) -> Bool {
        loadRecords().contains { key, rows in
            key != sessionID && rows.contains { $0.runID == runID }
        }
    }

    @discardableResult
    func markUnresolved(runID: String, sessionID: String) -> Bool {
        mutate(sessionID: sessionID) { rows, _ in
            guard let index = rows.firstIndex(where: {
                $0.runID == runID && $0.terminal == nil
                    && !$0.released && !$0.historySettled
            }) else { return false }
            rows[index].unresolved = true
            rows[index].queued = false
            if rows.contains(where: { $0.order > rows[index].order }) {
                rows[index].superseded = true
            }
            return true
        }
    }

    @discardableResult
    func clearUnresolved(runID: String, sessionID: String) -> Bool {
        mutate(sessionID: sessionID) { rows, _ in
            guard let index = rows.firstIndex(where: {
                $0.runID == runID && $0.unresolved
            }) else { return false }
            rows[index].unresolved = false
            return true
        }
    }

    @discardableResult
    func recordTerminal(runID: String, sessionID: String,
                        outcome: RunTerminalStatus, output: String? = nil) -> Bool {
        mutate(sessionID: sessionID) { rows, _ in
            guard let index = rows.firstIndex(where: { $0.runID == runID }) else {
                return false
            }
            guard !rows[index].released else { return false }
            if let existing = rows[index].terminal {
                guard existing == outcome else { return false }
                if let output, !output.isEmpty {
                    rows[index].output = terminalOutput(
                        sessionID: sessionID,
                        runID: runID,
                        in: rows
                    ) ?? output
                }
                return true
            }
            rows[index].terminal = outcome
            rows[index].unresolved = false
            rows[index].queued = false
            rows[index].foreground = false
            rows[index].output = terminalOutput(
                sessionID: sessionID,
                runID: runID,
                in: rows
            ) ?? output.flatMap { $0.isEmpty ? nil : $0 }
            return true
        }
    }

    func terminalOutcome(sessionID: String, runID: String) -> RunTerminalStatus? {
        loadRecords()[sessionID]?
            .first(where: { $0.runID == runID })?.terminal
    }

    func terminalOutput(sessionID: String, runID: String) -> String? {
        terminalOutput(
            sessionID: sessionID,
            runID: runID,
            in: loadRecords()[sessionID] ?? []
        )
    }

    private func terminalOutput(sessionID: String, runID: String,
                                in rows: [RunRecord]) -> String? {
        guard let record = rows.first(where: { $0.runID == runID }) else {
            return nil
        }
        if let output = record.output, !output.isEmpty { return output }
        if let output = outputStore(sessionID: sessionID),
           let text = output.loadGatewayOutput(runID: runID).value,
           !text.isEmpty {
            return text
        }
        if let legacy = decode([String: LegacyTerminal].self, key: terminalKey)?[sessionID],
           legacy.runID == runID {
            return legacy.output.flatMap { $0.isEmpty ? nil : $0 }
        }
        return nil
    }

    func retireTerminalOutput(sessionID: String, runID: String) {
        guard let output = outputStore(sessionID: sessionID) else { return }
        _ = output.removeGatewayOutput(runID: runID)
    }

    func discardTerminal(sessionID: String) {
        _ = mutate(sessionID: sessionID) { rows, _ in
            var changed = false
            for index in rows.indices where rows[index].terminal != nil {
                rows[index].terminal = nil
                rows[index].output = nil
                changed = true
            }
            return changed
        }
    }

    func wasUserReleased(sessionID: String, runID: String) -> Bool {
        loadRecords()[sessionID]?
            .first(where: { $0.runID == runID })?.released == true
    }

    func wasHistorySettled(sessionID: String, runID: String) -> Bool {
        loadRecords()[sessionID]?
            .first(where: { $0.runID == runID })?.historySettled == true
    }

    func canSettleHistoryContent(sessionID: String, runID: String) -> Bool {
        guard isValid, !persistenceFailed,
              let rows = loadRecords()[sessionID],
              let record = rows.first(where: { $0.runID == runID }) else {
            return false
        }
        return record.isOpen
            && (currentRecord(in: rows)?.runID == runID
                || unresolvedRecord(in: rows)?.runID == runID)
    }

    func settledHistoryRunID(sessionID: String) -> String? {
        let rows = loadRecords()[sessionID] ?? []
        guard currentRecord(in: rows) == nil,
              unresolvedRecord(in: rows) == nil else { return nil }
        return rows.last(where: { $0.historySettled })?.runID
    }

    func historySettlement(sessionID: String,
                           runID: String) -> HistoryContentSettlement? {
        let records = loadRecords()
        guard let rows = records[sessionID],
              let record = rows.first(where: { $0.runID == runID }),
              currentRecord(in: rows)?.runID == runID
                || unresolvedRecord(in: rows)?.runID == runID
                || record.historySettled else {
            return nil
        }
        return record.settlement
    }

    func restoreHistorySettlement(_ proof: HistoryContentSettlement,
                                  sessionID: String, runID: String) -> Bool {
        guard isValid, !runID.isEmpty,
              !wasUserReleased(sessionID: sessionID, runID: runID) else {
            return false
        }
        if let existing = historySettlement(sessionID: sessionID, runID: runID) {
            return existing == proof
                && settleHistoryContent(sessionID: sessionID, runID: runID)
        }
        return mutate(sessionID: sessionID) { rows, _ in
            guard let index = rows.firstIndex(where: { $0.runID == runID }) else {
                return false
            }
            rows[index].settlement = proof
            rows[index].historySettled = true
            rows[index].unresolved = false
            return true
        }
    }

    @discardableResult
    func settleHistoryContent(sessionID: String, runID: String,
                              proof: HistoryContentSettlement? = nil) -> Bool {
        mutate(sessionID: sessionID) { rows, _ in
            guard let index = rows.firstIndex(where: {
                $0.runID == runID && !$0.released
            }) else { return false }
            if let proof {
                if let existing = rows[index].settlement, existing != proof {
                    return false
                }
                rows[index].settlement = proof
            }
            rows[index].historySettled = true
            rows[index].unresolved = false
            return true
        }
    }

    func canReleaseMissingRun(sessionID: String, runID: String) -> Bool {
        guard isValid, !persistenceFailed,
              let rows = loadRecords()[sessionID],
              let record = rows.first(where: { $0.runID == runID }) else {
            return false
        }
        return record.isOpen
            && (currentRecord(in: rows)?.runID == runID
                || unresolvedRecord(in: rows)?.runID == runID)
    }

    @discardableResult
    func releaseMissingRun(sessionID: String, runID: String) -> Bool {
        guard canReleaseMissingRun(sessionID: sessionID, runID: runID) else {
            return false
        }
        return mutate(sessionID: sessionID) { rows, _ in
            guard let index = rows.firstIndex(where: { $0.runID == runID }) else {
                return false
            }
            rows[index].released = true
            rows[index].unresolved = false
            return true
        }
    }

    func settledRunID(sessionID: String) -> String? {
        let rows = loadRecords()[sessionID] ?? []
        guard currentRecord(in: rows) == nil,
              unresolvedRecord(in: rows) == nil else { return nil }
        return rows.last(where: {
            $0.terminal != nil || $0.historySettled
        })?.runID
    }

    func finish(runID: String) {
        guard !runID.isEmpty else { return }
        var records = loadRecords()
        guard let sessionID = records.first(where: { _, rows in
            rows.contains { $0.runID == runID }
        })?.key else { return }
        var rows = records[sessionID] ?? []
        guard let index = rows.firstIndex(where: { $0.runID == runID }) else {
            return
        }
        if rows[index].terminal == nil { rows[index].released = true }
        rows[index].queued = false
        rows[index].unresolved = false
        records[sessionID] = rows
        _ = persistRecords(records)
    }

    func forgetSession(sessionID: String) {
        var records = loadRecords()
        guard records.removeValue(forKey: sessionID) != nil else { return }
        _ = persistRecords(records)
        _ = outputStore(sessionID: sessionID)?.remove()
    }

    private func settlementKey(sessionID: String, runID: String) -> String {
        "\(sessionID.utf8.count):\(sessionID)\(runID.utf8.count):\(runID)"
    }

    private static func diagnose(_ message: String) {
        _ = try? FileHandle.standardError.write(
            contentsOf: Data(("[HermesNative][gateway-run] " + message + "\n").utf8)
        )
    }

    static func removeAll(instanceID: String, accountScope: String? = nil,
                          defaults: UserDefaults = .standard) {
        let prefix = "HermesNative.gatewayRuns.v1." + instanceID + "|"
        let generationPrefix = "HermesNative.gatewayRunGeneration.v1." + instanceID + "|"
        func remove(account: String) {
            for suffix in [
                "", ".records", ".unresolved", ".terminals", ".userReleased",
                ".historySettled", ".historySettlements", ".records.migrated",
            ] {
                defaults.removeObject(forKey: prefix + account + suffix)
            }
            defaults.set(UUID().uuidString, forKey: generationPrefix + account)
        }
        if let accountScope {
            remove(account: accountScope)
            return
        }
        let suffixes = [
            ".records", ".historySettlements", ".historySettled",
            ".userReleased", ".unresolved", ".terminals", ".records.migrated",
        ]
        let accounts = Set(defaults.dictionaryRepresentation().keys.compactMap { key in
            ScopedKey.tupleSuffix(
                key,
                prefixes: [prefix, generationPrefix],
                suffixes: suffixes
            ).flatMap { $0.isEmpty ? nil : $0 }
        })
        accounts.forEach { remove(account: $0) }
    }
}
