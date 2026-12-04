import SwiftUI
import UIKit
import ImageIO

struct InlineImageSource: Sendable {
    let raw: String
    let baseURL: URL
    let sessionID: String
    let accountScope: String
    let authorization: AttachmentAuthorization

    init(raw: String, baseURL: URL, sessionID: String, accountScope: String = "", authorization: AttachmentAuthorization = .anonymous) {
        self.raw = raw
        self.baseURL = baseURL
        self.sessionID = sessionID
        self.accountScope = accountScope
        self.authorization = authorization}
    var policy: AttachmentPreviewPolicy? { try? AttachmentPreviewPolicy(baseURL: baseURL, authorization: authorization) }
    var internalPath: String? { policy?.internalFilePath(from: raw) }
    var externalURL: URL? {
        guard internalPath == nil, InlineImageKind.isHTTP(raw) else { return nil }
        return URL(string: raw)}
    var isExternal: Bool {
        guard InlineImageKind.isHTTP(raw) else { return false }
        return policy == nil || internalPath == nil}

    func data() async throws -> Data {
        try Task.checkCancellation()
        guard let policy else { throw AttachmentError.unsafeURL }
        if let path = internalPath { return try await AttachmentPreviewLoader(policy: policy).imageData(sessionID: sessionID, attachment: Self.uploaded(path: path)) }
        if let url = externalURL {
            guard ExternalInlineImageURLPolicy.mayRequest(url) else { throw AttachmentError.unsafeURL }
            return try await RemoteImageDataLoader().data(for: url)}
        guard !InlineImageKind.hasUnsafeScheme(raw) else { throw AttachmentError.unsafeURL }
        return try await AttachmentPreviewLoader(policy: policy).imageData(sessionID: sessionID, attachment: Self.uploaded(path: raw))}

    static func uploaded(path: String) -> UploadedAttachment {
        let mime = AttachmentKind.mime(forPathExtension: InlineImageKind.pathExtension(path))
        return UploadedAttachment(name: (path as NSString).lastPathComponent, path: path, size: 0, mime: mime.isEmpty ? "image/png" : mime, isImage: true)}
}

@MainActor final class RemoteImageLoader {
    static let shared = RemoteImageLoader()
    private let cache = NSCache<NSString, UIImage>()
    private let authenticatedCache = NSCache<NSString, UIImage>()
    private enum WorkKey: Hashable, Sendable { case remote(URL), authenticated(String) }
    private let work = SharedAsyncResourcePool<WorkKey, DecodedRemoteImage>(maxConcurrent: 3)
    nonisolated(unsafe) private var memoryObserver: NSObjectProtocol?
    private struct DecodedRemoteImage: @unchecked Sendable { let image: UIImage }

    private init() {
        cache.countLimit = 32
        cache.totalCostLimit = 32 * 1024 * 1024
        authenticatedCache.countLimit = 48
        authenticatedCache.totalCostLimit = 24 * 1024 * 1024
        memoryObserver = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.cache.removeAllObjects()
                self?.authenticatedCache.removeAllObjects()}}}
    deinit { if let memoryObserver { NotificationCenter.default.removeObserver(memoryObserver) } }
    func purgeAuthenticated() { authenticatedCache.removeAllObjects() }

    func load(_ url: URL) async throws -> UIImage {
        try Task.checkCancellation()
        if let hit = cache.object(forKey: url.absoluteString as NSString) { return hit }
        guard ExternalInlineImageURLPolicy.mayRequest(url) else { throw AttachmentError.unsafeURL }
        let result = try await work.value(for: .remote(url)) { try await Self.decode(RemoteImageDataLoader().data(for: url)) }
        try Task.checkCancellation()
        Self.store(result.image, in: cache, key: url.absoluteString)
        return result.image}

    func load(path raw: String, baseURL: URL, sessionID: String, accountScope: String = "", authorization: AttachmentAuthorization = .anonymous) async throws -> UIImage {
        let source = InlineImageSource(raw: raw, baseURL: baseURL, sessionID: sessionID, accountScope: accountScope, authorization: authorization)
        if let url = source.externalURL { return try await load(url) }
        guard let policy = source.policy else { throw AttachmentError.unsafeURL }
        let path = source.internalPath ?? raw
        guard !InlineImageKind.hasUnsafeScheme(path) else { throw AttachmentError.unsafeURL }
        let key = accountScope.isEmpty ? nil : Self.key(scope: accountScope, baseURL: baseURL, sessionID: sessionID, path: path)
        if let key, let hit = authenticatedCache.object(forKey: key as NSString) { return hit }
        let result = try await work.value(for: .authenticated(key ?? UUID().uuidString)) {
            let data = try await AttachmentPreviewLoader(policy: policy).imageData(sessionID: sessionID, attachment: InlineImageSource.uploaded(path: path))
            return try await Self.decode(data)}
        try Task.checkCancellation()
        if let key { Self.store(result.image, in: authenticatedCache, key: key) }
        return result.image}

    func data(path raw: String, baseURL: URL, sessionID: String, accountScope: String = "", authorization: AttachmentAuthorization = .anonymous) async throws -> Data { try await InlineImageSource(raw: raw, baseURL: baseURL, sessionID: sessionID, accountScope: accountScope, authorization: authorization).data() }

    private static func store(_ image: UIImage, in cache: NSCache<NSString, UIImage>, key: String) {
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        cache.setObject(image, forKey: key as NSString, cost: cost)}
    private static func key(scope: String, baseURL: URL, sessionID: String, path: String) -> String { [scope, baseURL.absoluteString, sessionID, path].joined(separator: "\u{1}") }
    nonisolated private static func decode(_ data: Data) async throws -> DecodedRemoteImage {
        try Task.checkCancellation()
        guard let image = await Task.detached(priority: .userInitiated, operation: { InlineImageDecoder.downsample(data, maxPixel: 1600) }).value else { throw AttachmentError.unsupportedPreview }
        try Task.checkCancellation()
        return DecodedRemoteImage(image: image)}
}

enum InlineImageDecoder {
    nonisolated static func downsample(_ data: Data, maxPixel: Int) -> UIImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options), let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any], let width = props[kCGImagePropertyPixelWidth] as? NSNumber, let height = props[kCGImagePropertyPixelHeight] as? NSNumber, width.doubleValue > 0, height.doubleValue > 0, width.doubleValue * height.doubleValue <= 100_000_000 else { return nil }
        let thumbnail: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: maxPixel, kCGImageSourceShouldCacheImmediately: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnail as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)}
}

struct InlineImageView: View {
    let raw: String
    let baseURL: URL
    let sessionID: String
    var onTap: ((UIImage) -> Void)?
    var ratioScope: String
    var tile: Bool
    var authorization: AttachmentAuthorization
    @State private var layoutRatio: CGFloat?
    @State private var image: UIImage?
    @State private var failed = false
    @State private var failureReason: String?
    @State private var attempt = 0
    @State private var approvedExternalSource: String?

    init(raw: String, baseURL: URL, sessionID: String, ratio: CGFloat? = nil, onTap: ((UIImage) -> Void)? = nil, ratioScope: String = "", tile: Bool = false, authorization: AttachmentAuthorization = .anonymous) {
        self.raw = raw
        self.baseURL = baseURL
        self.sessionID = sessionID
        self.onTap = onTap
        self.ratioScope = ratioScope
        self.tile = tile
        self.authorization = authorization
        _layoutRatio = State(initialValue: InlineImageLayout.normalized(ratio))}
    private var source: InlineImageSource { InlineImageSource(raw: raw, baseURL: baseURL, sessionID: sessionID, accountScope: ratioScope, authorization: authorization) }
    private var sourceIdentity: String { [baseURL.absoluteString, sessionID, ratioScope, raw].joined(separator: "\u{1}") }
    private var awaitingConsent: Bool { source.isExternal && approvedExternalSource != sourceIdentity }
    private var isLong: Bool { InlineImageLayout.isLong(ratio: layoutRatio) }
    private var accessibilityText: String {
        if awaitingConsent { return "外部图片，轻点后才会连接第三方服务器" }
        if failed { return "图片加载失败：\(failureReason ?? "未知原因")，轻点重试" }
        return isLong ? "长图，轻点查看" : "图片"}

    var body: some View {
        box.background(AppTheme.softFill).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous)).overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AppTheme.hairline)).contentShape(Rectangle()).onTapGesture(perform: activate).task(id: "\(sourceIdentity)|\(attempt)") {
            guard !awaitingConsent else { return }
            await load()
        }.accessibilityLabel(accessibilityText).accessibilityIdentifier("hermes-chat-image").accessibilityValue(awaitingConsent ? "需要确认外部连接" : image != nil ? "已加载" : failed ? "加载失败" : "正在加载").accessibilityAddTraits(.isButton).accessibilityAction { activate() }}

    private func activate() {
        if awaitingConsent {
            approvedExternalSource = sourceIdentity
            attempt += 1
        } else if let image {
            onTap?(image)
        } else if failed {
            attempt += 1}}

    @ViewBuilder private var box: some View { AttachmentImageFrame(ratio: layoutRatio, tile: tile) { if tile { GeometryReader { proxy in if let image { Image(uiImage: image).resizable().scaledToFill().frame(width: proxy.size.width, height: proxy.size.height, alignment: .top).clipped() } else { content.frame(width: proxy.size.width, height: proxy.size.height) } }.clipped().overlay(alignment: .bottomTrailing) { if isLong { longBadge } } } else if isLong { longBox } else { content.frame(maxWidth: .infinity, maxHeight: .infinity) } } }

    private var longBadge: some View { Text("长图").font(.caption2).padding(6).background(.ultraThinMaterial, in: Capsule()).padding(6) }
    private var longBox: some View { ZStack(alignment: .top) { if let image, let ratio = layoutRatio { GeometryReader { proxy in Image(uiImage: image).resizable().frame(width: proxy.size.width, height: max(proxy.size.width * ratio, InlineImageLayout.longHeight)) } } else { content } }.frame(maxWidth: .infinity).frame(height: InlineImageLayout.longHeight).clipped().overlay(alignment: .bottom) { LinearGradient(colors: [.clear, Color.black.opacity(0.18)], startPoint: .top, endPoint: .bottom).frame(height: 36).allowsHitTesting(false) }.overlay(alignment: .bottomTrailing) { longBadge.allowsHitTesting(false) } }
    @ViewBuilder private var content: some View {
        if awaitingConsent {
            VStack(spacing: 6) {
                Image(systemName: "hand.tap").foregroundStyle(.secondary)
                Text("外部图片 · 点按加载").font(.caption2).foregroundStyle(.secondary)}
        } else if let image {
            Image(uiImage: image).resizable().scaledToFit()
        } else if failed {
            VStack(spacing: 6) {
                Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary)
                Text("图片无法加载：\(failureReason ?? "未知原因")").font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center).lineLimit(3)
                Text("轻点重试").font(.caption2).foregroundStyle(.secondary)}
        } else {
            ProgressView().controlSize(.small)}}
    private func load() async {
        image = nil
        failed = false
        failureReason = nil
        let writeToken = ImageRatioStore.shared.token(scope: ratioScope)
        do {
            let loaded = try await RemoteImageLoader.shared.load(path: raw, baseURL: baseURL, sessionID: sessionID, accountScope: ratioScope, authorization: authorization)
            try Task.checkCancellation()
            image = loaded
            if loaded.size.width > 0, loaded.size.height > 0 { ImageRatioStore.shared.remember(token: writeToken, sessionID: sessionID, path: raw, ratio: loaded.size.height / loaded.size.width) }
        } catch is CancellationError {} catch {
            guard !Task.isCancelled else { return }
            failureReason = AttachmentImageFailurePresentation.reason(for: error)
            failed = true}}
}
