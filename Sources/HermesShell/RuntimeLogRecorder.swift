import Foundation

struct RuntimeLogToken: Hashable, Sendable {
    let scope: RuntimeLogScope
    let generation: UInt64
}

@MainActor
final class RuntimeLogRecorder {
    static let shared = RuntimeLogRecorder()

    enum Level: String, Codable, CaseIterable {
        case debug, info, warning, error

        var rank: Int {
            switch self {
            case .debug: return 0
            case .info: return 1
            case .warning: return 2
            case .error: return 3
            }
        }

        var marker: String {
            switch self {
            case .debug: return "D"
            case .info: return "I"
            case .warning: return "W"
            case .error: return "E"
            }
        }
    }

    struct Entry: Codable {
        let time: String
        let level: String
        let tag: String
        let message: String
    }

    struct ScopeSummary: Identifiable, Hashable {
        let key: String
        let label: String
        let isApp: Bool
        let entryCount: Int
        let lastUsed: UInt64
        var id: String { key }
    }

    private static let capacity = 512
    private static let maxScopes = 12
    private static let maxMessageBytes = 2048
    private static let summaryLimit = 20

    private var buffers: [String: RuntimeLogBuffer<Entry>] = [:]
    private var generations: [String: UInt64] = [:]
    private var scopes: [String: RuntimeLogScope] = [:]
    private var nextGeneration: UInt64 = 0
    private var lastUsed: [String: UInt64] = [:]
    private var labels: [String: String] = [:]
    private var clock: UInt64 = 0
    private var activeToken: RuntimeLogToken?
    private var appScopeKey: String?
    private let localFile: URL

    init(localDirectory: URL? = nil) {
        localFile = localDirectory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("HermesRuntimeLog", isDirectory: true)
    }

    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    // MARK: - 作用域生命周期

    @discardableResult
    func beginScope(instanceID: String, accountScope: String, sessionID: String,
                    label: String = "") -> RuntimeLogToken {
        let scope = RuntimeLogScope(instanceID: instanceID, accountScope: accountScope, sessionID: sessionID)
        let key = scope.key
        nextGeneration &+= 1
        let next = nextGeneration
        generations[key] = next
        scopes[key] = scope
        if buffers[key] == nil {
            buffers[key] = RuntimeLogBuffer<Entry>(capacity: Self.capacity)
        }
        labels[key] = label.isEmpty ? Self.fallbackLabel(scope) : label
        touch(key)
        let token = RuntimeLogToken(scope: scope, generation: next)
        activeToken = token
        pruneScopes()
        return token
    }

    @discardableResult
    func configureAppScope(instanceID: String, accountScope: String) -> RuntimeLogToken {
        let scope = RuntimeLogScope(instanceID: instanceID, accountScope: accountScope, sessionID: "")
        let key = scope.key
        if buffers[key] == nil {
            buffers[key] = RuntimeLogBuffer<Entry>(capacity: Self.capacity)
            nextGeneration &+= 1
            generations[key] = nextGeneration
            labels[key] = "应用"
        }
        scopes[key] = scope
        appScopeKey = key
        if let activeToken, !sameAccount(activeToken.scope, scope) { self.activeToken = nil }
        touch(key)
        pruneScopes()
        return RuntimeLogToken(scope: scope, generation: generations[key] ?? 1)
    }

    func recordApp(_ level: Level, _ tag: String, _ message: String) {
        guard let key = appScopeKey else { return }
        append(level: level, tag: tag, message: message, key: key)
    }

    func endScope(_ token: RuntimeLogToken? = nil) {
        if let token, let active = activeToken, token != active { return }
        activeToken = nil
    }

    func currentToken() -> RuntimeLogToken? { activeToken }

    // MARK: - 记录 / 快照

    func record(_ level: Level = .info, _ tag: String, _ message: String,
                token: RuntimeLogToken? = nil) {
        guard let target = token ?? activeToken, isValid(target) else { return }
        append(level: level, tag: tag, message: message, key: target.scope.key)
    }

    private func append(level: Level, tag: String, message: String, key: String) {
        let entry = Entry(time: Self.formatter.string(from: Date()),
            level: level.rawValue,
            tag: Self.sanitize(tag, limit: 64),
            message: Self.sanitize(message, limit: Self.maxMessageBytes))
        var buffer = buffers[key] ?? RuntimeLogBuffer<Entry>(capacity: Self.capacity)
        buffer.append(entry)
        buffers[key] = buffer
        touch(key)
    }

    func snapshot(token: RuntimeLogToken? = nil) -> String {
        guard let target = token ?? activeToken, isValid(target) else { return "" }
        return lines(forKey: target.scope.key)
    }

    func snapshot(scopeKey: String) -> String {
        guard buffers[scopeKey] != nil, canRead(scopeKey) else { return "" }
        return lines(forKey: scopeKey)
    }

    func recentScopes() -> [ScopeSummary] {
        buffers.compactMap { key, buffer -> ScopeSummary? in
            guard !buffer.elements.isEmpty, canRead(key) else { return nil }
            let isApp = key == appScopeKey
            return ScopeSummary(key: key,
                                label: labels[key] ?? "未命名",
                                isApp: isApp,
                                entryCount: buffer.elements.count,
                                lastUsed: lastUsed[key] ?? 0)
        }
        .sorted { lhs, rhs in
            if lhs.isApp != rhs.isApp { return lhs.isApp }
            if lhs.lastUsed != rhs.lastUsed { return lhs.lastUsed > rhs.lastUsed }
            return lhs.label < rhs.label
        }
    }

    func export(token: RuntimeLogToken? = nil) -> (filename: String, text: String)? {
        guard let target = token ?? activeToken, isValid(target) else { return nil }
        return export(scopeKey: target.scope.key)
    }

    func export(scopeKey: String) -> (filename: String, text: String)? {
        guard buffers[scopeKey] != nil, canRead(scopeKey) else { return nil }
        let body = lines(forKey: scopeKey)
        guard !body.isEmpty else { return nil }
        let summary = problemSummary(forKey: scopeKey)
        let text = summary.isEmpty ? body : summary + "\n\n" + body
        let stamp = Int(Date().timeIntervalSince1970)
        let name = "runtime-log-\(Self.safeKey(scopeKey))-\(stamp).txt"
        return (name, text)
    }

    private func problemSummary(forKey key: String) -> String {
        let problems = (buffers[key]?.elements ?? [])
            .filter { ($0.level == Level.warning.rawValue || $0.level == Level.error.rawValue) }
        guard !problems.isEmpty else { return "" }
        let recent = problems.suffix(Self.summaryLimit).reversed()
        var out = "== 问题摘要（\(problems.count) 条，最近 \(recent.count) 条）=="
        for entry in recent {
            let level = Level(rawValue: entry.level) ?? .info
            out += "\n[\(entry.time)] \(level.marker) \(entry.tag) \(entry.message)"
        }
        return out
    }

    func diagnosticProblemSummary(maximumCategories: Int = 12) -> String {
        struct Bucket {
            var count = 0
            var latest = ""
        }
        var buckets: [String: Bucket] = [:]
        for (key, buffer) in buffers where canRead(key) {
            for entry in buffer.elements {
                guard entry.level == Level.warning.rawValue || entry.level == Level.error.rawValue else {
                    continue
                }
                let tag = Self.sanitize(entry.tag, limit: 64)
                let bucketKey = "\(entry.level)|\(tag)"
                var bucket = buckets[bucketKey] ?? Bucket()
                bucket.count += 1
                bucket.latest = max(bucket.latest, entry.time)
                buckets[bucketKey] = bucket
            }
        }
        guard !buckets.isEmpty else {
            return "运行时问题摘要：暂无警告或错误（只统计当前账号的本机内存日志）。"
        }
        let selected = buckets.sorted { lhs, rhs in
            if lhs.value.count != rhs.value.count { return lhs.value.count > rhs.value.count }
            return lhs.key < rhs.key
        }.prefix(max(1, maximumCategories))
        var lines = [
            "运行时问题摘要：\(buckets.values.reduce(0) { $0 + $1.count }) 条；"
                + "只含级别、模块、次数和最近时间，不含正文、标识、地址或凭据。"
        ]
        for (key, bucket) in selected {
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            let level = Level(rawValue: parts.first ?? "") ?? .warning
            let tag = parts.count > 1 ? parts[1] : "unknown"
            lines.append("[\(bucket.latest)] \(level.marker) \(tag) ×\(bucket.count)")
        }
        if buckets.count > selected.count {
            lines.append("另有 \(buckets.count - selected.count) 个模块未展开。")
        }
        return lines.joined(separator: "\n")
    }

    private func lines(forKey key: String) -> String {
        (buffers[key]?.elements ?? [])
            .map { entry in
                let level = Level(rawValue: entry.level) ?? .info
                return "[\(entry.time)] \(level.marker) \(entry.tag) \(entry.message)"
            }
            .joined(separator: "\n")
    }

    // MARK: - 本地留底（无自动上报）

    func flush(sessionID: String, baseURL: URL?, token: RuntimeLogToken? = nil) {
        guard let target = token ?? activeToken, isValid(target),
              target.scope.sessionID == sessionID, !sessionID.isEmpty else { return }
        if let baseURL = baseURL, baseURL.host == nil { return }
        let text = lines(forKey: target.scope.key)
        guard !text.isEmpty else { return }
        let data = Data(text.utf8)
        let stamp = Int(Date().timeIntervalSince1970)
        let filename = "runtime-log-v2-\(target.scope.accountFileKey)-\(target.scope.scopeFileKey)-\(stamp)-\(UUID().uuidString).txt"
        let localFile = self.localFile
        DispatchQueue.global(qos: .utility).async {
            try? RuntimeLogStorage.save(data, in: localFile, filename: filename)
        }
    }

    func localDirectory() -> URL { localFile }

    func localSnapshots() -> [URL] {
        guard let appScopeKey, let account = scopes[appScopeKey] else { return [] }
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        let items = (try? manager.contentsOfDirectory(at: localFile, includingPropertiesForKeys: Array(keys))) ?? []
        let prefix = "runtime-log-v2-\(account.accountFileKey)-"
        return items.compactMap { url -> (URL, Date)? in
            guard url.lastPathComponent.hasPrefix("runtime-log-"), url.pathExtension == "txt",
                  url.lastPathComponent.hasPrefix(prefix),
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
            return (url, values.contentModificationDate ?? .distantPast)
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }

    // MARK: - 显式导出

    // MARK: - 辅助

    var scopeCount: Int { buffers.count }

    private func isValid(_ token: RuntimeLogToken) -> Bool {
        buffers[token.scope.key] != nil && generations[token.scope.key] == token.generation
    }

    private func sameAccount(_ lhs: RuntimeLogScope, _ rhs: RuntimeLogScope) -> Bool {
        lhs.instanceID == rhs.instanceID && lhs.accountScope == rhs.accountScope
    }

    private func canRead(_ key: String) -> Bool {
        guard let appScopeKey, let account = scopes[appScopeKey] else { return false }
        guard let scope = scopes[key] else { return false }
        return sameAccount(account, scope)
    }

    private func touch(_ key: String) {
        clock &+= 1
        lastUsed[key] = clock
    }

    private func pruneScopes() {
        while buffers.count > Self.maxScopes {
            var protected: Set<String> = []
            if let active = activeToken?.scope.key { protected.insert(active) }
            if let app = appScopeKey { protected.insert(app) }
            let candidates = lastUsed.filter { !protected.contains($0.key) && buffers[$0.key] != nil }
            guard let oldest = candidates.min(by: { $0.value < $1.value })?.key else { break }
            buffers.removeValue(forKey: oldest)
            lastUsed.removeValue(forKey: oldest)
            generations.removeValue(forKey: oldest)
            scopes.removeValue(forKey: oldest)
            labels.removeValue(forKey: oldest)
        }
    }

    private static func fallbackLabel(_ scope: RuntimeLogScope) -> String {
        if scope.sessionID.isEmpty { return "应用" }
        return "会话 " + String(scope.sessionID.prefix(8))
    }

    private static func sanitize(_ raw: String, limit: Int) -> String {
        var text = replace(#"(?im)\b(?:set-cookie|cookie)\s*:\s*[^\r\n]*"#, in: raw, template: "cookie=<redacted>")
        text = replace(#"(?i)\b(?:authorization|proxy-authorization)\s*[:=]\s*(?:(?:bearer|basic)\s+)?[^\s,;\r\n]+"#,
                       in: text, template: "authorization=<redacted>")
        text = replace(#"(?i)([\"']?\b(?:cookie|(?:access[_-]?|refresh[_-]?)?token|(?:api[_-]?)?key|authorization|password|secret)[\"']?\s*[:=]\s*)(?:\"(?:\\.|[^\"\\])*\"|'(?:\\.|[^'\\])*'|[^\s&,;\}\]]+)"#,
                       in: text, template: "$1<redacted>")
        text = replace(#"(?i)(https?://)(?:[^/\s@]+@)([^\s]+)"#, in: text, template: "$1$2")
        text = replace(#"(?i)(https?://[^\s?#]+)[?#][^\s]*"#, in: text, template: "$1")
        text = String(String.UnicodeScalarView(text.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? UnicodeScalar(32) : $0
        }))
        text = replace(#"(?:/[^\s:："]+)+/([^/\s:："]+)"#, in: text, template: "$1")
        return String(decoding: text.utf8.prefix(limit), as: UTF8.self)
    }

    private static func replace(_ pattern: String, in text: String, template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func safeKey(_ key: String) -> String {
        guard let data = Data(base64Encoded: key),
              let tuple = try? JSONDecoder().decode([String].self, from: data), tuple.count == 3 else { return UUID().uuidString }
        return RuntimeLogScope(instanceID: tuple[0], accountScope: tuple[1], sessionID: tuple[2]).scopeFileKey
    }
}
