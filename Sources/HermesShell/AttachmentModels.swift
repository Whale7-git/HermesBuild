import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum AttachmentError: LocalizedError, Equatable {
    case invalidMetadata, invalidMultipart, tooMany, tooLarge, unsafeURL, unsupportedPreview, uploadFailed, http(Int)
    var errorDescription: String? {
        switch self {
        case .invalidMetadata: return "附件信息无效"
        case .invalidMultipart: return "附件名称、类型或上传边界无效"
        case .tooMany: return "附件数量已达上限，请先移除一个再添加"
        case .tooLarge: return "附件超过大小限制（包含上传封装）"
        case .uploadFailed: return "附件上传失败，原始草稿已保留；检查网络后重试发送"
        case .unsafeURL: return "已阻止非当前实例的附件请求"
        case .unsupportedPreview: return "此文件类型不支持安全图片预览"
        case .http(let code):
            switch code {
            case 401: return "登录已失效，请重新登录"
            case 403: return "当前账号无权访问此附件"
            case 404: return "服务器找不到附件文件"
            case 408: return "附件请求超时，请稍后重试"
            case 413: return "附件过大，无法上传"
            case 429: return "请求过于频繁，请稍后重试"
            case 500...599: return "服务暂时不可用，请稍后重试"
            default: return "附件请求失败，请稍后重试"
            }
        }
    }
}

enum AttachmentImageFailurePresentation {
    static func reason(for error: Error) -> String {
        if let failure = error as? AttachmentError {
            switch failure {
            case .http(401), .http(403): return "无权读取此附件，请检查当前实例登录状态"
            case .http(404): return "服务器找不到附件文件"
            case .http(let status):
                switch status {
                case 408: return "附件请求超时，请稍后重试"
                case 429: return "请求过于频繁，请稍后重试"
                case 500...599: return "服务暂时不可用，请稍后重试"
                default: return "附件请求失败，请稍后重试"
                }
            case .unsafeURL: return "附件来源或路径未通过安全校验"
            case .unsupportedPreview: return "服务器未返回受支持的图片格式"
            case .tooLarge: return "图片超过预览大小限制"
            case .uploadFailed: return "附件上传失败"
            case .invalidMetadata, .invalidMultipart, .tooMany:
                return "附件元数据不完整"
            }
        }
        if let failure = error as? URLError {
            switch failure.code {
            case .timedOut: return "附件请求超时"
            case .notConnectedToInternet, .networkConnectionLost:
                return "网络连接中断"
            case .cannotFindHost, .cannotConnectToHost:
                return "无法连接附件服务器"
            default: return "附件网络请求失败"
            }
        }
        return "无法读取图片，请重试"
    }
}

enum AttachmentFilenameSanitizer {
    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format: return true
        default: return false
        }
    }

    static func lastComponent(_ raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        return normalized.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
    }

    static func sanitize(_ value: String, maxBytes: Int,
                         escapingQuotes: Bool = true,
                         preserveExtension: Bool = true) -> String {
        let mapped = value.precomposedStringWithCanonicalMapping.unicodeScalars.map { scalar -> String in
            if isInvisible(scalar) { return "_" }
            if escapingQuotes && scalar == "\"" { return "_" }
            return String(scalar)
        }.joined()
        return truncateUTF8(mapped, maxBytes: maxBytes, preserveExtension: preserveExtension)
    }

    static func truncateUTF8(_ value: String, maxBytes: Int, preserveExtension: Bool = true) -> String {
        guard maxBytes > 0 else { return "" }
        guard value.utf8.count > maxBytes else { return value }
        let ext = preserveExtension ? (value as NSString).pathExtension : ""
        let stem = preserveExtension ? (value as NSString).deletingPathExtension : value
        let suffix = ext.isEmpty || stem.isEmpty || ext.utf8.count > 16 ? "" : "." + ext
        let source = suffix.isEmpty ? value : stem
        let budget = maxBytes - suffix.utf8.count
        var kept = ""
        var used = 0
        for character in source {
            let width = String(character).utf8.count
            if used + width > budget { break }
            kept.append(character)
            used += width
        }
        return kept.isEmpty ? "" : kept + suffix
    }

    static func headerLeaf(_ raw: String) -> String? {
        let safe = sanitize(lastComponent(raw), maxBytes: 200)
        guard !safe.isEmpty, !safe.allSatisfy({ $0 == "." }) else { return nil }
        return safe
    }

    static func safeLeaf(_ raw: String) -> String? {
        let components = raw.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains(".."), !components.contains(".") else { return nil }
        let safe = sanitize(components.last.map(String.init) ?? "", maxBytes: 200, escapingQuotes: false)
        guard !safe.isEmpty, !safe.allSatisfy({ $0 == "." }) else { return nil }
        return safe
    }
}

struct AttachmentMultipart: Sendable {
    static let defaultMaxBytes = 20 * 1024 * 1024
    let body: Data
    let boundary: String

    init(sessionID: String, filename: String, mime: String, data: Data,
         boundary: String = "Hermes-" + UUID().uuidString, maxBytes: Int = defaultMaxBytes) throws {
        let allowedBoundary = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
        let mimePattern = #"^[A-Za-z0-9!#$&^_.+-]+/[A-Za-z0-9!#$&^_.+-]+$"#
        guard !sessionID.isEmpty, !boundary.isEmpty, boundary.utf8.count <= 70,
              boundary.unicodeScalars.allSatisfy({ allowedBoundary.contains($0) }),
              mime.range(of: mimePattern, options: .regularExpression) != nil else { throw AttachmentError.invalidMultipart }
        guard maxBytes > 0, data.count <= maxBytes else { throw AttachmentError.tooLarge }
        guard let safe = AttachmentFilenameSanitizer.headerLeaf(filename) else { throw AttachmentError.invalidMultipart }
        let marker = Data(("--" + boundary).utf8)
        guard data.range(of: marker) == nil, !sessionID.contains("--" + boundary), !safe.contains("--" + boundary) else { throw AttachmentError.invalidMultipart }
        var encoded = Data(("--\(boundary)\r\nContent-Disposition: form-data; name=\"session_id\"\r\n\r\n\(sessionID)\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(safe)\"\r\nContent-Type: \(mime)\r\n\r\n").utf8)
        guard encoded.count <= maxBytes - data.count else { throw AttachmentError.tooLarge }
        encoded.append(data)
        let tail = Data(("\r\n--\(boundary)--\r\n").utf8)
        guard tail.count <= maxBytes - encoded.count else { throw AttachmentError.tooLarge }
        encoded.append(tail)
        self.body = encoded
        self.boundary = boundary
    }

    func request(baseURL: URL, route: String = "v1/files",
                 authorization: AttachmentAuthorization = .bearer("")) throws -> URLRequest {
        guard route == "v1/files", ["http", "https"].contains(baseURL.scheme?.lowercased() ?? ""), baseURL.host != nil,
              baseURL.user == nil, baseURL.password == nil, baseURL.query == nil, baseURL.fragment == nil else { throw AttachmentError.unsafeURL }
        var request = URLRequest(url: baseURL.appendingPathComponent(route))
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = 120
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false
        if let header = authorization.header {
            request.setValue(header, forHTTPHeaderField: "Authorization")
        }
        return request
    }
}

enum AttachmentUploadState: Equatable, Sendable {
    case queued
    case uploading(Double)
    case ready(UploadedAttachment)
    case failed(String)
}

struct AttachmentDraft: Identifiable, Sendable {
    let id: UUID
    let name: String
    let mime: String
    fileprivate(set) var data: Data
    let byteCount: Int
    fileprivate(set) var state: AttachmentUploadState = .queued
    fileprivate var attempt: UUID?
    fileprivate(set) var reuploading = false

    init(id: UUID, name: String, mime: String, data: Data, declaredByteCount: Int? = nil) {
        self.id = id
        self.name = name
        self.mime = mime
        self.data = data
        self.byteCount = declaredByteCount ?? data.count
    }

    var releasesBytesAfterUpload: Bool { true }

    var canResumeUpload: Bool {
        switch state {
        case .queued, .failed: return !data.isEmpty
        default: return false
        }
    }
}

struct PersistedAttachmentDraft: Codable, Equatable, Sendable {
    enum State: Codable, Equatable, Sendable {
        case pending
        case ready(UploadedAttachment)
    }

    let id: UUID
    let name: String
    let mime: String
    let byteCount: Int
    let data: Data
    let state: State
    let reuploading: Bool
}

struct PersistedAttachmentBatch: Codable, Equatable, Sendable {
    let version: Int
    let sessionID: String
    let items: [PersistedAttachmentDraft]

    static let currentVersion = 1

    func removingSettledPaths(_ paths: Set<String>) -> PersistedAttachmentBatch {
        let retained = items.filter { item in
            guard case .ready(let uploaded) = item.state else { return true }
            return !paths.contains(uploaded.path)
        }
        return PersistedAttachmentBatch(version: version, sessionID: sessionID, items: retained)
    }
}

struct AttachmentBatch: Sendable {
    private(set) var sessionID: String
    private(set) var items: [AttachmentDraft] = []
    private(set) var restoreSizeMismatches = 0
    let maxCount: Int
    let maxTotalBytes: Int
    init(sessionID: String, maxCount: Int = 8, maxTotalBytes: Int = 40 * 1024 * 1024) {
        self.sessionID = sessionID
        self.maxCount = maxCount
        self.maxTotalBytes = maxTotalBytes
    }
    var canSend: Bool { items.allSatisfy { if case .ready = $0.state { return true }; return false } }
    mutating func append(name: String, mime: String, data: Data) throws -> UUID {
        guard !sessionID.isEmpty, !name.isEmpty, !mime.isEmpty else { throw AttachmentError.invalidMetadata }
        guard items.count < maxCount else { throw AttachmentError.tooMany }
        guard data.count <= AttachmentMultipart.defaultMaxBytes,
              data.count <= maxTotalBytes - items.reduce(0, { $0 + $1.byteCount }) else {
            throw AttachmentError.tooLarge
        }
        let id = UUID()
        items.append(AttachmentDraft(id:id, name:name, mime:mime, data:data))
        return id
    }
    mutating func begin(_ id: UUID) throws -> UUID {
        guard let index = items.firstIndex(where:{$0.id == id}) else { throw AttachmentError.invalidMetadata }
        switch items[index].state {
        case .queued, .failed: break
        default: throw AttachmentError.invalidMetadata
        }
        guard !items[index].data.isEmpty else { throw AttachmentError.invalidMetadata }
        let attempt = UUID()
        items[index].attempt = attempt
        items[index].state = .uploading(0)
        return attempt
    }
    private func current(_ id: UUID, attempt: UUID) -> Int? {
        items.firstIndex { item in
            guard item.id == id, item.attempt == attempt else { return false }
            if case .uploading = item.state { return true }
            return false
        }
    }
    @discardableResult
    mutating func progress(_ id: UUID, attempt: UUID, fraction: Double) -> Bool {
        guard fraction.isFinite, let index = current(id, attempt:attempt),
              case .uploading(let previous) = items[index].state else { return false }
        let next = min(1, max(0, fraction))
        guard next > previous else { return false }
        items[index].state = .uploading(next)
        return true
    }
    @discardableResult
    mutating func complete(_ id: UUID, attempt: UUID, attachment: UploadedAttachment) -> Bool {
        guard let index = current(id, attempt:attempt) else { return false }
        items[index].state = .ready(attachment)
        if items[index].releasesBytesAfterUpload { items[index].data = Data() }
        return true
    }
    @discardableResult
    mutating func fail(_ id: UUID, attempt: UUID, message: String) -> Bool {
        guard let index = current(id, attempt:attempt) else { return false }
        items[index].state = .failed(message)
        return true
    }
    mutating func remove(_ id: UUID) { items.removeAll { $0.id == id } }
    mutating func requeue(_ id: UUID) throws {
        guard let index = items.firstIndex(where: { $0.id == id }),
              case .failed = items[index].state,
              !items[index].data.isEmpty else { throw AttachmentError.invalidMetadata }
        items[index].attempt = nil
        items[index].state = .queued
    }
    @discardableResult
    mutating func suspendUploading() -> Bool {
        var changed = false
        for index in items.indices {
            if case .uploading = items[index].state {
                items[index].attempt = nil
                items[index].state = .queued
                changed = true
            }
        }
        return changed
    }
    mutating func replace(_ id: UUID, name: String, mime: String, data: Data) throws {
        guard let index = items.firstIndex(where: { $0.id == id }),
              !name.isEmpty, !mime.isEmpty, !data.isEmpty else { throw AttachmentError.invalidMetadata }
        let others = items.filter { $0.id != id }.reduce(0) { $0 + $1.byteCount }
        guard data.count <= AttachmentMultipart.defaultMaxBytes,
              data.count <= maxTotalBytes - others else { throw AttachmentError.tooLarge }
        items[index] = AttachmentDraft(id: id, name: name, mime: mime, data: data)
        items[index].reuploading = true
    }
    mutating func reset(sessionID: String) {
        self.sessionID = sessionID
        items.removeAll()
        restoreSizeMismatches = 0
    }

    mutating func restoreReady(_ payloads: [ChatAttachmentPayload]) {
        for p in payloads {
            guard items.count < maxCount else { return }
            guard p.size >= 0, p.size <= AttachmentMultipart.defaultMaxBytes,
                  p.size <= maxTotalBytes - items.reduce(0, { $0 + $1.byteCount }) else { continue }
            let uploaded = UploadedAttachment(name: p.name, path: p.path,
                                              size: p.size, mime: p.mime,
                                              isImage: p.isImage)
            var draft = AttachmentDraft(id: UUID(), name: p.name, mime: p.mime,
                                        data: Data(), declaredByteCount: p.size)
            draft.state = .ready(uploaded)
            items.append(draft)
        }
    }

    var persistedValue: PersistedAttachmentBatch {
        PersistedAttachmentBatch(
            version: PersistedAttachmentBatch.currentVersion,
            sessionID: sessionID,
            items: items.map { item in
                let state: PersistedAttachmentDraft.State
                switch item.state {
                case .ready(let uploaded):
                    state = .ready(uploaded)
                case .queued, .uploading, .failed:
                    state = .pending
                }
                return PersistedAttachmentDraft(
                    id: item.id, name: item.name, mime: item.mime,
                    byteCount: item.byteCount, data: item.data, state: state,
                    reuploading: item.reuploading)
            })
    }

    mutating func restorePersisted(_ value: PersistedAttachmentBatch) throws {
        guard value.version == PersistedAttachmentBatch.currentVersion,
              value.sessionID == sessionID,
              value.items.count <= maxCount,
              Set(value.items.map(\.id)).count == value.items.count else {
            throw AttachmentError.invalidMetadata
        }
        var restored: [AttachmentDraft] = []
        var totalBytes = 0
        var sizeMismatches = 0
        for persisted in value.items {
            guard !persisted.name.isEmpty, !persisted.mime.isEmpty,
                  persisted.byteCount >= 0,
                  persisted.byteCount <= AttachmentMultipart.defaultMaxBytes,
                  persisted.data.count <= persisted.byteCount else {
                throw AttachmentError.tooLarge
            }
            let accountedBytes: Int
            switch persisted.state {
            case .ready(let uploaded):
                guard uploaded.name == persisted.name, uploaded.mime == persisted.mime,
                      uploaded.size >= 0,
                      uploaded.size <= AttachmentMultipart.defaultMaxBytes else {
                    throw AttachmentError.invalidMetadata
                }
                accountedBytes = max(persisted.byteCount, uploaded.size)
                if uploaded.size != persisted.byteCount { sizeMismatches += 1 }
            case .pending:
                accountedBytes = persisted.byteCount
            }
            guard accountedBytes <= maxTotalBytes - totalBytes else {
                throw AttachmentError.tooLarge
            }
            totalBytes += accountedBytes
            var item = AttachmentDraft(
                id: persisted.id, name: persisted.name, mime: persisted.mime,
                data: persisted.data, declaredByteCount: accountedBytes)
            item.reuploading = persisted.reuploading
            switch persisted.state {
            case .ready(let uploaded):
                item.state = .ready(uploaded)
                if item.releasesBytesAfterUpload { item.data = Data() }
            case .pending:
                guard !persisted.data.isEmpty,
                      persisted.data.count == persisted.byteCount else {
                    throw AttachmentError.invalidMetadata
                }
                item.state = .queued
            }
            restored.append(item)
        }
        items = restored
        restoreSizeMismatches = sizeMismatches
    }

    func payload(for sessionID: String) throws -> [UploadedAttachment] {
        guard self.sessionID == sessionID, canSend else { throw AttachmentError.invalidMetadata }
        return items.compactMap { if case .ready(let attachment) = $0.state { return attachment }; return nil }
    }
}

enum AttachmentKind: Equatable, Sendable {
    case image, video, audio, pdf, spreadsheet, archive, document, other
    var symbol: String {
        switch self {
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "waveform"
        case .pdf: return "doc.richtext"
        case .spreadsheet: return "tablecells"
        case .archive: return "archivebox"
        case .document: return "doc"
        case .other: return "doc"
        }
    }
    static func classify(name: String, mime: String) -> AttachmentKind {
        let type = mime.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        if type.hasPrefix("image/") {
            let raster = AttachmentPreviewPolicy.rasterMIMEs.contains(type)
            return raster ? .image : .other
        }
        if type.hasPrefix("video/") { return .video }
        if type.hasPrefix("audio/") { return .audio }
        if type == "application/pdf" { return .pdf }
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "xls", "xlsx", "numbers", "csv", "tsv": return .spreadsheet
        case "zip", "rar", "7z", "tar", "gz", "bz2", "xz": return .archive
        case "doc", "docx", "txt", "md", "rtf", "pages", "ppt", "pptx", "key": return .document
        default: return .other
        }
    }
    static func mime(forPathExtension ext: String) -> String {
        switch ext.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "heif": return "image/heif"
        case "tiff", "tif": return "image/tiff"
        case "bmp": return "image/bmp"
        default: return ""
        }
    }
    static func rasterImage(name: String) -> Bool {
        !mime(forPathExtension: (name as NSString).pathExtension).isEmpty
    }
}

enum AttachmentDownloadFiles {
    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var active = Set<String>()
    }
    private static let registry = Registry()
    private static var root: URL {
        FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("HermesDownloads", isDirectory: true).standardizedFileURL
    }

    static func createDestination(leaf: String) throws -> URL {
        guard !leaf.isEmpty, leaf != ".", leaf != "..",
              !leaf.contains("/"), !leaf.contains("\\"),
              !leaf.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw AttachmentError.invalidMetadata
        }
        return try registry.lock.withLock {
            let manager = FileManager.default
            guard !isSymlink(root) else { throw AttachmentError.unsafeURL }
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
            registry.active.insert(directory.path)
            return directory.appendingPathComponent(leaf)
        }
    }

    static func remove(_ url: URL) {
        registry.lock.withLock {
            guard url.isFileURL else { return }
            let normalized = url.standardizedFileURL
            let directory = normalized.deletingLastPathComponent()
            guard !isSymlink(root), directory.deletingLastPathComponent() == root,
                  UUID(uuidString: directory.lastPathComponent) != nil,
                  !isSymlink(directory), !isSymlink(normalized) else { return }
            registry.active.remove(directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @discardableResult
    static func purge(root overrideRoot: URL? = nil, keeping: Set<String> = []) -> Int {
        registry.lock.withLock {
            let manager = FileManager.default
            let target = overrideRoot ?? root
            guard !isSymlink(target) else { return 0 }
            let entries = (try? manager.contentsOfDirectory(at: target,
                                                            includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            var removed = 0
            for entry in entries {
                let name = entry.lastPathComponent
                guard UUID(uuidString: name) != nil, !keeping.contains(name) else { continue }
                guard !isSymlink(entry) else { continue }
                let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                guard isDirectory else { continue }
                guard !registry.active.contains(entry.path) else { continue }
                if (try? manager.removeItem(at: entry)) != nil { removed += 1 }
            }
            return removed
        }
    }

    static func cleanupExpired(maxAge: TimeInterval = 24 * 60 * 60,
                               maxTotalBytes: Int64 = 128 * 1024 * 1024) {
        registry.lock.withLock {
            let manager = FileManager.default
            guard !isSymlink(root) else { return }
            let files = (try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            let entries = files.compactMap { entry -> (URL, Date, Int64, Bool)? in
                guard !isSymlink(entry), let attrs = try? manager.attributesOfItem(atPath: entry.path) else { return nil }
                let directory = attrs[.type] as? FileAttributeType == .typeDirectory
                guard directory ? UUID(uuidString: entry.lastPathComponent) != nil : attrs[.type] as? FileAttributeType == .typeRegular else { return nil }
                let size: Int64
                if directory {
                    size = ((try? manager.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil)) ?? []).reduce(0) { total, child in
                        guard !isSymlink(child) else { return total }
                        return total + ((try? manager.attributesOfItem(atPath: child.path)[.size] as? NSNumber)?.int64Value ?? 0)
                    }
                } else { size = (attrs[.size] as? NSNumber)?.int64Value ?? 0 }
                return (entry, attrs[.modificationDate] as? Date ?? .distantPast, size, registry.active.contains(entry.path))
            }.sorted { $0.1 < $1.1 }
            var total = entries.reduce(Int64(0)) { $0 + $1.2 }
            for (entry, modified, size, active) in entries where !active {
                if -modified.timeIntervalSinceNow >= max(0, maxAge) || total > max(0, maxTotalBytes) {
                    if (try? manager.removeItem(at: entry)) != nil { total -= size }
                }
            }
        }
    }

    private static func isSymlink(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink
    }
}

enum AttachmentSessionConfiguration {
    static func hardened(_ configuration: URLSessionConfiguration,
                         requestTimeout: TimeInterval,
                         resourceTimeout: TimeInterval) -> URLSessionConfiguration {
        let config = (configuration.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpAdditionalHeaders = nil
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        return config
    }
}

enum AttachmentRequestAuthentication {
    static func apply(to request: inout URLRequest,
                      authorization: AttachmentAuthorization) {
        request.httpShouldHandleCookies = false
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        request.setValue(nil, forHTTPHeaderField: "Cookie")
        if let header = authorization.header {
            request.setValue(header, forHTTPHeaderField: "Authorization")
        }
    }
}

struct AttachmentFileDownloader: Sendable {
    let policy: AttachmentPreviewPolicy
    private let configuration: URLSessionConfiguration
    init(policy: AttachmentPreviewPolicy, configuration: URLSessionConfiguration = .ephemeral) {
        self.policy = policy
        self.configuration = AttachmentSessionConfiguration.hardened(configuration,
                                                                     requestTimeout: 60,
                                                                     resourceTimeout: 120)
    }
    static func safeLeaf(_ name: String) -> String? {
        AttachmentFilenameSanitizer.safeLeaf(name)
    }
    func download(sessionID: String, path: String, name: String,
                  progress: (@Sendable (AttachmentTransferProgress) -> Void)? = nil) async throws -> URL {
        try Task.checkCancellation()
        guard let leaf = Self.safeLeaf(name) else { throw AttachmentError.invalidMetadata }
        let request = try policy.downloadRequest(sessionID: sessionID, path: path, name: name)
        return try await fetch(request, leaf: leaf, progress: progress)
    }

    private func fetch(_ base: URLRequest, leaf: String,
                       progress: (@Sendable (AttachmentTransferProgress) -> Void)?) async throws -> URL {
        try Task.checkCancellation()
        var request = base
        guard let url = request.url, policy.allows(url) else { throw AttachmentError.unsafeURL }
        AttachmentRequestAuthentication.apply(to: &request, authorization: policy.authorization)
        let destination = try AttachmentDownloadFiles.createDestination(leaf: leaf)
        let transfer = AttachmentBoundedTransfer(destination: destination, progress: progress) { response in
            guard let http = response as? HTTPURLResponse,
                  let url = http.url, policy.allows(url) else {
                throw AttachmentError.unsafeURL
            }
            guard http.statusCode == 200 else { throw AttachmentError.http(http.statusCode) }
            try policy.validateDownloadResponse(size: Int(response.expectedContentLength))
        }
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfer.start(request: request, configuration: configuration, continuation: continuation)
            }
        } onCancel: { transfer.cancel() }
        do {
            try Task.checkCancellation()
        } catch {
            if case .file(let url) = result { AttachmentDownloadFiles.remove(url) }
            throw error
        }
        guard case .file(let url) = result else { throw AttachmentError.invalidMetadata }
        return url
    }
}

enum AttachmentFileImport {
    static func read(_ url: URL, maxBytes: Int = AttachmentMultipart.defaultMaxBytes) throws -> Data {
        guard url.isFileURL, maxBytes > 0 else { throw AttachmentError.invalidMetadata }
        #if os(iOS) || os(macOS)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        #endif
        let values = try url.resourceValues(forKeys:[.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw AttachmentError.invalidMetadata }
        if let size = values.fileSize, size > maxBytes { throw AttachmentError.tooLarge }
        let handle = try FileHandle(forReadingFrom:url)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount:65_536), !chunk.isEmpty {
            try Task.checkCancellation()
            guard chunk.count <= maxBytes - data.count else { throw AttachmentError.tooLarge }
            data.append(chunk)
        }
        return data
    }
}

struct AttachmentPreviewLoader: Sendable {
    let policy: AttachmentPreviewPolicy
    private let configuration: URLSessionConfiguration
    init(policy: AttachmentPreviewPolicy, configuration: URLSessionConfiguration = .ephemeral) {
        self.policy = policy
        self.configuration = AttachmentSessionConfiguration.hardened(configuration,
                                                                     requestTimeout: 30,
                                                                     resourceTimeout: 60)
    }
    func imageData(sessionID: String, attachment: UploadedAttachment,
                   progress: (@Sendable (AttachmentTransferProgress) -> Void)? = nil) async throws -> Data {
        try Task.checkCancellation()
        let request = try policy.request(sessionID: sessionID, attachment: attachment)
        return try await fetch(request, progress: progress)
    }

    private func fetch(_ base: URLRequest,
                       progress: (@Sendable (AttachmentTransferProgress) -> Void)?) async throws -> Data {
        try Task.checkCancellation()
        var request = base
        guard let url = request.url, policy.allows(url) else { throw AttachmentError.unsafeURL }
        AttachmentRequestAuthentication.apply(to: &request, authorization: policy.authorization)
        let transfer = AttachmentBoundedTransfer(progress: progress) { response in
            guard let http = response as? HTTPURLResponse,
                  let url = http.url, policy.allows(url) else {
                throw AttachmentError.unsafeURL
            }
            guard http.statusCode == 200 else { throw AttachmentError.http(http.statusCode) }
            try policy.validateResponse(
                mime: http.value(forHTTPHeaderField: "Content-Type"), size: 0)
        }
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfer.start(request:request, configuration:configuration, continuation:continuation)
            }
        } onCancel: { transfer.cancel() }
        try Task.checkCancellation()
        guard case .data(let data) = result else { throw AttachmentError.unsupportedPreview }
        return data
    }
}

struct RemoteImageDataLoader: Sendable {
    private let configuration: URLSessionConfiguration
    init(configuration: URLSessionConfiguration = .ephemeral) {
        self.configuration = AttachmentSessionConfiguration.hardened(configuration,
                                                                     requestTimeout: 20,
                                                                     resourceTimeout: 40)
    }

    func data(for url: URL,
              progress: (@Sendable (AttachmentTransferProgress) -> Void)? = nil) async throws -> Data {
        try Task.checkCancellation()
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.port.map({ (1...65535).contains($0) }) ?? true else { throw AttachmentError.unsafeURL }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        let transfer = AttachmentBoundedTransfer(progress: progress) { response in
            func port(_ value: URL) -> Int {
                value.port ?? (value.scheme?.lowercased() == "https" ? 443 : 80)
            }
            guard let http = response as? HTTPURLResponse, let responseURL = http.url,
                  responseURL.scheme?.lowercased() == url.scheme?.lowercased(),
                  responseURL.host?.lowercased() == url.host?.lowercased(),
                  port(responseURL) == port(url),
                  responseURL.user == nil, responseURL.password == nil else {
                throw AttachmentError.unsafeURL
            }
            guard http.statusCode == 200 else { throw AttachmentError.http(http.statusCode) }
            let mime = http.value(forHTTPHeaderField: "Content-Type")?
                .split(separator: ";").first?
                .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
            guard AttachmentPreviewPolicy.rasterMIMEs.contains(mime) else {
                throw AttachmentError.unsupportedPreview
            }
        }
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfer.start(request: request, configuration: configuration, continuation: continuation)
            }
        } onCancel: { transfer.cancel() }
        try Task.checkCancellation()
        guard case .data(let data) = result else { throw AttachmentError.unsupportedPreview }
        return data
    }
}

class AttachmentRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {}
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private enum AttachmentBoundedResult {
    case data(Data)
    case file(URL)
}

private final class AttachmentBoundedTransfer:
    AttachmentRedirectGuard, URLSessionDataDelegate, @unchecked Sendable
{
    private enum Destination {
        case memory
        case file(URL)
    }

    private let destination: Destination
    private let validate: @Sendable (URLResponse) throws -> Void
    private let progress: (@Sendable (AttachmentTransferProgress) -> Void)?
    private let lock = NSLock()
    private var buffer = Data()
    private var continuation: CheckedContinuation<AttachmentBoundedResult, Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var handle: FileHandle?
    private var received = 0
    private var expected: Int?
    private var lastProgress = 0.0
    private var finished = false
    private var accepted = false

    init(destination: URL, progress: (@Sendable (AttachmentTransferProgress) -> Void)?,
         validate: @escaping @Sendable (URLResponse) throws -> Void) {
        self.destination = .file(destination)
        self.progress = progress
        self.validate = validate
    }

    init(progress: (@Sendable (AttachmentTransferProgress) -> Void)? = nil,
         validate: @escaping @Sendable (URLResponse) throws -> Void) {
        destination = .memory
        self.progress = progress
        self.validate = validate
    }

    func start(request: URLRequest, configuration: URLSessionConfiguration,
               continuation: CheckedContinuation<AttachmentBoundedResult, Error>) {
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        let task = session.dataTask(with: request)
        let shouldStart = lock.withLock {
            guard !finished else { return false }
            self.continuation = continuation
            self.session = session
            self.task = task
            return true
        }
        if shouldStart { task.resume() }
        else {
            session.invalidateAndCancel()
            continuation.resume(throwing: CancellationError())
        }
    }

    func cancel() { finish(.failure(CancellationError())) }

    private func finish(_ result: Result<AttachmentBoundedResult, Error>) {
        let values = lock.withLock {
            () -> (CheckedContinuation<AttachmentBoundedResult, Error>?, URLSession?, FileHandle?)? in
            guard !finished else { return nil }
            finished = true
            let values = (continuation, session, handle)
            continuation = nil
            session = nil
            task = nil
            handle = nil
            buffer.removeAll()
            return values
        }
        guard let values else { return }
        values.2?.closeFile()
        values.1?.invalidateAndCancel()
        if case .failure = result, case .file(let url) = destination {
            AttachmentDownloadFiles.remove(url)
        }
        if case .success = result {
            progress?(AttachmentTransferProgress(receivedBytes: received, expectedBytes: expected))
        }
        values.0?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            try validate(response)
            let length = response.expectedContentLength
            guard length <= AttachmentMultipart.defaultMaxBytes else {
                throw AttachmentError.tooLarge
            }
            let opened = try lock.withLock { () throws -> Bool in
                guard !finished else { return false }
                if case .file(let url) = destination {
                    _ = FileManager.default.createFile(atPath: url.path, contents: nil)
                    handle = try FileHandle(forWritingTo: url)
                }
                accepted = true
                expected = length >= 0 ? Int(length) : nil
                return true
            }
            guard opened else { throw CancellationError() }
            progress?(AttachmentTransferProgress(
                receivedBytes: 0, expectedBytes: length >= 0 ? Int(length) : nil))
            completionHandler(.allow)
        } catch {
            finish(.failure(error))
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let result = lock.withLock { () -> (Error?, AttachmentTransferProgress?) in
            guard !finished else { return (nil, nil) }
            guard data.count <= AttachmentMultipart.defaultMaxBytes - received else {
                return (AttachmentError.tooLarge, nil)
            }
            do {
                switch destination {
                case .memory:
                    buffer.append(data)
                case .file:
                    guard let handle else { return (AttachmentError.invalidMetadata, nil) }
                    try handle.write(contentsOf: data)
                }
                received += data.count
                let now = ProcessInfo.processInfo.systemUptime
                guard now - lastProgress >= 0.1 else { return (nil, nil) }
                lastProgress = now
                return (nil, AttachmentTransferProgress(
                    receivedBytes: received, expectedBytes: expected))
            } catch {
                return (error, nil)
            }
        }
        if let event = result.1 { progress?(event) }
        if let error = result.0 { finish(.failure(error)) }
    }

    override func urlSession(
        _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
    ) {
        if let error { finish(.failure(error)); return }
        let result = lock.withLock { () -> Result<AttachmentBoundedResult, Error> in
            guard accepted else { return .failure(AttachmentError.invalidMetadata) }
            switch destination {
            case .memory: return .success(.data(buffer))
            case .file(let url): return .success(.file(url))
            }
        }
        finish(result)
    }
}

struct AttachmentPreviewPolicy: Sendable {
    let baseURL: URL
    let authorization: AttachmentAuthorization
    static let rasterMIMEs: Set<String> = ["image/png", "image/jpeg", "image/gif", "image/webp", "image/heic", "image/heif", "image/tiff", "image/bmp"]

    init(baseURL: URL, authorization: AttachmentAuthorization = .bearer("")) throws {
        guard ["http", "https"].contains(baseURL.scheme?.lowercased() ?? ""), baseURL.host != nil,
              baseURL.user == nil, baseURL.password == nil, baseURL.query == nil, baseURL.fragment == nil,
              !baseURL.path.split(separator: "/").contains("..") else { throw AttachmentError.unsafeURL }
        self.baseURL = baseURL
        self.authorization = authorization
    }
    private func matchesOrigin(_ url: URL) -> Bool {
        func port(_ url: URL) -> Int { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80) }
        return url.scheme?.lowercased() == baseURL.scheme?.lowercased()
            && url.host?.lowercased() == baseURL.host?.lowercased() && port(url) == port(baseURL)
            && url.user == nil && url.password == nil && url.fragment == nil
    }

    func allows(_ url: URL) -> Bool {
        matchesOrigin(url) && url.path == baseURL.appendingPathComponent("v1/files/by-path").path
    }

    private func recognizesStoredLink(_ url: URL) -> Bool {
        guard matchesOrigin(url) else { return false }
        return ["v1/files/by-path", "api/file/raw", "api/media"].contains {
            url.path == baseURL.appendingPathComponent($0).path
        }
    }

    func internalFilePath(from raw: String) -> String? {
        guard !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let components = URLComponents(string: raw), let url = components.url, recognizesStoredLink(url) else { return nil }
        let paths = (components.queryItems ?? []).filter { $0.name == "path" }
        guard paths.count == 1, let path = paths.first?.value, !path.isEmpty,
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !path.hasPrefix("//"), URLComponents(string: path)?.scheme == nil else { return nil }
        return path
    }

    private static func containsParentTraversal(_ path: String) -> Bool {
        func hasDotDotSegment(_ value: String) -> Bool {
            value.replacingOccurrences(of: "\\", with: "/")
                .split(separator: "/", omittingEmptySubsequences: false)
                .contains { $0 == ".." }
        }
        var candidate = path
        for _ in 0..<4 {
            if hasDotDotSegment(candidate) { return true }
            guard let decoded = candidate.removingPercentEncoding, decoded != candidate else {
                return false
            }
            candidate = decoded
        }
        return hasDotDotSegment(candidate)
    }

    private func opaqueFilePath(_ raw: String) throws -> String {
        if let path = internalFilePath(from: raw) {
            guard !Self.containsParentTraversal(path) else { throw AttachmentError.unsafeURL }
            return path
        }
        guard !raw.isEmpty, !raw.hasPrefix("//"), URLComponents(string: raw)?.scheme == nil,
              !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !Self.containsParentTraversal(raw) else { throw AttachmentError.unsafeURL }
        return raw
    }

    private func composeRequest(route: String, items: [URLQueryItem],
                                accept: String, timeout: TimeInterval) throws -> URLRequest {
        guard var parts = URLComponents(url: baseURL.appendingPathComponent(route),
                                        resolvingAgainstBaseURL: false) else { throw AttachmentError.unsafeURL }
        parts.queryItems = items
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url, allows(url) else { throw AttachmentError.unsafeURL }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        return request
    }

    func request(sessionID: String, attachment: UploadedAttachment) throws -> URLRequest {
        guard !sessionID.isEmpty else { throw AttachmentError.invalidMetadata }
        guard attachment.isImage, Self.rasterMIMEs.contains(attachment.mime.lowercased()) else { throw AttachmentError.unsupportedPreview }
        var request = try gatewayFileRequest(path: attachment.path)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30
        return request
    }
    func validateResponse(mime: String?, size: Int) throws {
        let type = mime?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        guard Self.rasterMIMEs.contains(type) else { throw AttachmentError.unsupportedPreview }
        guard size >= 0, size <= AttachmentMultipart.defaultMaxBytes else { throw AttachmentError.tooLarge }
    }

    func downloadRequest(sessionID: String, path: String, name: String) throws -> URLRequest {
        guard !sessionID.isEmpty, !path.isEmpty else { throw AttachmentError.invalidMetadata }
        return try gatewayFileRequest(path: path)
    }
    func validateDownloadResponse(size: Int) throws {
        guard size >= -1, size <= AttachmentMultipart.defaultMaxBytes else { throw AttachmentError.tooLarge }
    }

    func mediaRequest(sessionID: String, path: String) throws -> URLRequest {
        guard !sessionID.isEmpty else { throw AttachmentError.invalidMetadata }
        return try gatewayFileRequest(path: path)
    }

    func gatewayFileRequest(path: String) throws -> URLRequest {
        guard !path.isEmpty else { throw AttachmentError.invalidMetadata }
        let path = try opaqueFilePath(path)
        return try composeRequest(route: "v1/files/by-path",
                                  items: [URLQueryItem(name: "path", value: path)],
                                  accept: "application/octet-stream", timeout: 60)
    }
}

struct UploadedAttachment: Codable, Equatable, Sendable {
    let name: String
    let path: String
    let size: Int
    let mime: String
    let isImage: Bool

    enum CodingKeys: String, CodingKey {
        case name, path, size, mime
        case isImage = "is_image"
    }
    private struct UploadResponse: Decodable {
        let filename: String
        let path: String
        let size: Int?
        let bytes: Int?
        let mime: String
        let is_image: Bool?

        var byteCount: Int { size ?? bytes ?? 0 }
    }
    init(name: String, path: String, size: Int, mime: String, isImage: Bool) {
        self.name = name; self.path = path; self.size = size; self.mime = mime; self.isImage = isImage
    }

    init(data: Data) throws {
        let response = try JSONDecoder().decode(UploadResponse.self, from: data)
        guard !response.filename.isEmpty, !response.path.isEmpty, response.byteCount >= 0,
              !response.mime.isEmpty, !response.path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw AttachmentError.invalidMetadata }
        let safeName = Self.sanitizeFilename(response.filename, maxLength: 200)
        let safeMime = Self.sanitizeMime(response.mime, maxLength: 128)
        guard !safeName.isEmpty, !safeMime.isEmpty, !safeName.allSatisfy({ $0 == "." }) else { throw AttachmentError.invalidMetadata }
        name = safeName
        path = response.path
        size = response.byteCount
        mime = safeMime
        isImage = response.is_image ?? safeMime.lowercased().hasPrefix("image/")
    }

    private static func sanitizeFilename(_ value: String, maxLength: Int) -> String {
        AttachmentFilenameSanitizer.sanitize(value, maxBytes: maxLength,
                                             escapingQuotes: false, preserveExtension: true)
    }

    private static func sanitizeMime(_ value: String, maxLength: Int) -> String {
        AttachmentFilenameSanitizer.sanitize(value, maxBytes: maxLength,
                                             escapingQuotes: false, preserveExtension: false)
    }
}

extension ChatAttachmentPayload {
    init(uploaded: UploadedAttachment) {
        self.init(name: uploaded.name, path: uploaded.path, mime: uploaded.mime,
                  size: uploaded.size, isImage: uploaded.isImage)
    }
}
