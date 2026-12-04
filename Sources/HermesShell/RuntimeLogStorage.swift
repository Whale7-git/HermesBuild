import Foundation

struct RuntimeLogBuffer<Element> {
    private var storage: [Element?]
    private var start = 0
    private(set) var count = 0

    init(capacity: Int) { storage = Array(repeating: nil, count: max(1, capacity)) }
    mutating func append(_ value: Element) {
        if count < storage.count { storage[(start + count) % storage.count] = value; count += 1 }
        else { storage[start] = value; start = (start + 1) % storage.count }
    }
    var elements: [Element] { (0..<count).compactMap { storage[(start + $0) % storage.count] } }
}

enum RuntimeLogStorage {
    private static let lock = NSLock()

    static func save(_ data: Data, in directory: URL, filename: String,
                     maxFiles: Int = 8, maxBytes: Int = 2 * 1024 * 1024) throws {
        lock.lock()
        defer { lock.unlock() }
        guard filename.hasPrefix("runtime-log-"), filename.hasSuffix(".txt"),
              filename == (filename as NSString).lastPathComponent,
              data.count <= maxBytes else { return }
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            #if os(iOS)
            try data.write(to: directory.appendingPathComponent(filename),
                           options: [.atomic, .completeFileProtection])
            #else
            try data.write(to: directory.appendingPathComponent(filename), options: .atomic)
            #endif
        } catch {
            Self.reportWriteFailure(error, filename: filename, directory: directory)
            throw error
        }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let candidates = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
            .compactMap { url -> (url: URL, size: Int, date: Date)? in
                guard url.lastPathComponent.hasPrefix("runtime-log-"), url.pathExtension == "txt",
                      let values = try? url.resourceValues(forKeys: keys),
                      values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
                return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
            }.sorted { $0.date == $1.date ? $0.url.lastPathComponent > $1.url.lastPathComponent : $0.date > $1.date }
        var retained = 0
        for (index, candidate) in candidates.enumerated() {
            if index >= max(0, maxFiles) || candidate.size > maxBytes - retained {
                try? manager.removeItem(at: candidate.url)
            } else { retained += candidate.size }
        }
    }

    private static func reportWriteFailure(_ error: Error, filename: String, directory: URL) {
        let line = "runtime-log write failed: \(filename) in \(directory.path): \(error.localizedDescription)\n"
        _ = try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
    }
}

struct RuntimeLogScope: Hashable, Codable, Sendable {
    let instanceID: String
    let accountScope: String
    let sessionID: String

    var key: String { Self.encodedTuple([instanceID, accountScope, sessionID]) }

    var accountFileKey: String {
        Self.fileKey(Self.encodedData([instanceID, accountScope]))
    }

    var scopeFileKey: String { Self.fileKey(Data(key.utf8)) }

    private static func encodedTuple(_ values: [String]) -> String {
        encodedData(values).base64EncodedString()
    }

    private static func encodedData(_ values: [String]) -> Data {
        if let data = try? JSONEncoder().encode(values) { return data }
        let fallback = values.map { "\($0.utf8.count):\($0)" }.joined()
        return Data(("len:" + fallback).utf8)
    }

    private static func fileKey(_ data: Data) -> String {
        var first: UInt64 = 14695981039346656037
        var second: UInt64 = 7809847782465536322
        for byte in data {
            first = (first ^ UInt64(byte)) &* 1099511628211
            second = (second ^ UInt64(byte)) &* 14029467366897019727
        }
        return String(format: "%016llx%016llx", first, second)
    }
}

enum RuntimeLogUploadPolicy {
    static let defaultEnabled = false
    static func shouldSubmit(enabled: Bool, scopeMatches: Bool) -> Bool {
        enabled && scopeMatches
    }
}
