import SwiftUI
import UIKit
import QuickLook

struct HistoryAttachment: Identifiable, Equatable {
    let id: String
    let path: String
    let label: String
    let isRemote: Bool
    let kind: AttachmentKind

    static func parse(_ paths: [String], baseURL: URL?) -> [HistoryAttachment] {
        var seen = Set<String>()
        return paths.compactMap { raw in
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, seen.insert(value).inserted else { return nil }
            if let baseURL, let policy = try? AttachmentPreviewPolicy(baseURL: baseURL),
               let path = policy.internalFilePath(from: value) {
                let label = (path as NSString).lastPathComponent
                let kind = InlineImageKind.isRaster(path)
                    ? AttachmentKind.image : AttachmentKind.classify(name: label, mime: "application/octet-stream")
                return HistoryAttachment(id: value, path: path, label: label, isRemote: false, kind: kind)
            }
            let label = (value as NSString).lastPathComponent.isEmpty ? value : (value as NSString).lastPathComponent
            if let url = URL(string: value), let scheme = url.scheme?.lowercased() {
                guard scheme == "http" || scheme == "https", url.user == nil, url.password == nil else { return nil }
                let kind: AttachmentKind = InlineImageKind.isRaster(value)
                    ? .image : AttachmentKind.classify(name: label, mime: "application/octet-stream")
                return HistoryAttachment(id: value, path: value, label: label,
                    isRemote: !sameOrigin(url, baseURL), kind: kind)
            }
            let kind = AttachmentKind.rasterImage(name: label)
                ? AttachmentKind.image : AttachmentKind.classify(name: label, mime: "application/octet-stream")
            return HistoryAttachment(id: value, path: value, label: label, isRemote: false, kind: kind)
        }
    }

    private static func sameOrigin(_ url: URL, _ baseURL: URL?) -> Bool {
        guard let base = baseURL, url.scheme?.lowercased() == base.scheme?.lowercased(),
              url.host?.lowercased() == base.host?.lowercased(),
              url.user == nil, url.password == nil, base.user == nil, base.password == nil else { return false }
        func port(_ u: URL) -> Int { u.port ?? (u.scheme?.lowercased() == "https" ? 443 : 80) }
        return port(url) == port(base)
    }
}

private struct AttachmentPresentation: Identifiable {
    let id: UUID
    let item: HistoryAttachment
    let intent: AttachmentInteractionState.Intent
    let localURL: URL?
    let baseURL: URL
    let sessionID: String
    let lifetime: AttachmentPresentationLifetime
    var images: [HistoryAttachment] = []
    var authorization: AttachmentAuthorization = .anonymous
}

@MainActor
private final class AttachmentInteractionController: ObservableObject {
    @Published private(set) var state = AttachmentInteractionState()
    @Published var presentation: AttachmentPresentation? {
        didSet {
            if presentation == nil, let previous = oldValue { endLocalPresentation(previous.id) }
        }
    }
    private var task: Task<Void, Never>?
    private var lease: AttachmentPresentationLifetime?
    private var heldTicket: UUID?
    private static var scheduledCleanup = false

    deinit {
        task?.cancel()
        if let heldTicket {
            Task { @MainActor in AttachmentPresentationGate.shared.release(heldTicket) }
        }
    }

    func activate(scope: String) {
        if !Self.scheduledCleanup {
            Self.scheduledCleanup = true
            Task.detached(priority: .utility) { AttachmentDownloadFiles.cleanupExpired() }
        }
        if state.scope != scope { retire() }
        state.activate(scope: scope)
    }

    func retire() {
        state.deactivate()
        task?.cancel()
        task = nil
        if lease == nil { releaseGate() }
        presentation = nil
        lease = nil
    }

    func cancel() {
        task?.cancel()
        task = nil
        state.cancel()
        if lease == nil { releaseGate() }
    }

    func start(_ item: HistoryAttachment, intent: AttachmentInteractionState.Intent,
               baseURL: URL, sessionID: String, images: [HistoryAttachment] = [],
               authorization: AttachmentAuthorization = .anonymous) {
        guard let ticket = state.begin(itemID: item.id, intent: intent) else { return }
        guard AttachmentPresentationGate.shared.reserve(ticket.id) else {
            state.fail(ticket, message: "请先完成当前附件操作，再打开其他附件。")
            return
        }
        heldTicket = ticket.id
        if intent == .image {
            guard state.present(ticket) else { releaseGate(); return }
            stage(ticket, item: item, url: nil, baseURL: baseURL, sessionID: sessionID,
                  images: images, authorization: authorization)
            return
        }
        task = Task { [weak self] in
            do {
                let policy = try AttachmentPreviewPolicy(baseURL: baseURL, authorization: authorization)
                let url = try await AttachmentFileDownloader(policy: policy).download(
                    sessionID: sessionID, path: item.path, name: item.label,
                    progress: { [weak self] progress in
                        Task { @MainActor [weak self] in
                            self?.record(ticket, received: progress.receivedBytes, expected: progress.expectedBytes)
                        }
                    })
                guard let self, !Task.isCancelled, self.state.present(ticket) else {
                    AttachmentDownloadFiles.remove(url)
                    return
                }
                self.task = nil
                self.stage(ticket, item: item, url: url, baseURL: baseURL, sessionID: sessionID)
            } catch {
                guard let self, self.state.pending == ticket else { return }
                self.task = nil
                if Task.isCancelled || error is CancellationError { self.state.cancel() }
                else { self.state.fail(ticket, message: error.localizedDescription) }
                self.releaseGate()
            }
        }
    }

    private func record(_ ticket: AttachmentInteractionState.Ticket, received: Int, expected: Int?) {
        state.progress(ticket, received: received, expected: expected)
    }

    func requestDismissal(id: UUID) {
        guard presentation?.id == id else { return }
        presentation = nil
    }

    private func endLocalPresentation(_ id: UUID) {
        guard state.dismissed(id) else { return }
        lease = nil
    }

    private func stage(_ ticket: AttachmentInteractionState.Ticket, item: HistoryAttachment,
                       url: URL?, baseURL: URL, sessionID: String, images: [HistoryAttachment] = [],
                       authorization: AttachmentAuthorization = .anonymous) {
        let id = ticket.id
        let lifetime = AttachmentPresentationLifetime {
            if let url { AttachmentDownloadFiles.remove(url) }
            Task { @MainActor in AttachmentPresentationGate.shared.release(id) }
        }
        heldTicket = nil // ownership transfers to the independent lifetime
        lease = lifetime
        presentation = AttachmentPresentation(id: id, item: item, intent: ticket.intent,
            localURL: url, baseURL: baseURL, sessionID: sessionID, lifetime: lifetime,
            images: images, authorization: authorization)
    }

    private func releaseGate() {
        if let heldTicket { AttachmentPresentationGate.shared.release(heldTicket) }
        heldTicket = nil
    }
}

private struct AttachmentInteractionHost: ViewModifier {
    @ObservedObject var interaction: AttachmentInteractionController
    let scope: String
    let accountScope: String
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .onAppear { interaction.activate(scope: scope) }
            .onChange(of: scope) { _, next in interaction.activate(scope: next) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background, interaction.state.pending != nil { interaction.retire() }
                else if phase == .active { interaction.activate(scope: scope) }
            }
            .onDisappear { interaction.retire() }
            .sheet(item: $interaction.presentation) { route in
                switch route.intent {
                case .image:
                    NavigationStack {
                        HistoryAttachmentGallery(
                            items: route.images.isEmpty ? [route.item] : route.images,
                            selectedID: route.item.id, baseURL: route.baseURL,
                            sessionID: route.sessionID, authorization: route.authorization,
                            accountScope: accountScope)
                            .background(AttachmentLifetimeKeeper(lifetime: route.lifetime)
                                .frame(width: 0, height: 0))
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("完成") { interaction.requestDismissal(id: route.id) }
                                }
                            }
                    }
                case .preview:
                    if let url = route.localURL {
                        NavigationStack {
                            AttachmentQuickLook(url: url, lifetime: route.lifetime)
                                .navigationTitle(route.item.label)
                                .navigationBarTitleDisplayMode(.inline)
                                .toolbar {
                                    ToolbarItem(placement: .confirmationAction) {
                                        Button("完成") { interaction.requestDismissal(id: route.id) }
                                    }
                                }
                        }
                    }
                case .share:
                    if let url = route.localURL {
                        ShareSheet(items: [url], lifetime: route.lifetime) {
                            interaction.requestDismissal(id: route.id)
                        }
                        .presentationDetents([.medium, .large])
                    }
                }
            }
    }
}

struct AttachmentStrip: View {
    let paths: [String]
    let name: String
    let baseURL: URL
    let sessionID: String
    var authorization: AttachmentAuthorization = .anonymous
    var imageRatios: ImageRatioSnapshot = .empty
    var imageRatioScope: String = ""
    @StateObject private var interaction = AttachmentInteractionController()
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.openURL) private var openURL
    private var items: [HistoryAttachment] { HistoryAttachment.parse(paths, baseURL: baseURL) }
    private var images: [HistoryAttachment] { items.filter { $0.kind == .image } }
    private var scope: String { "\(baseURL.absoluteString)|\(sessionID)|\(name)|\(paths.joined(separator: "\u{1f}"))" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if images.count == 1, let item = images.first {
                imageTile(item, tile: false)
            } else if images.count > 1 {
                AttachmentTileLayout(singleColumn: dynamicTypeSize.isAccessibilitySize) {
                    ForEach(Array(images.prefix(AttachmentGridPlan.visibleCount(images.count)).enumerated()), id: \.element.id) { index, item in
                        let covered = index == 3 && AttachmentGridPlan.overflow(images.count) > 0
                        imageTile(item, tile: true)
                            .allowsHitTesting(!covered)
                            .overlay {
                                if covered {
                                    Button { start(item, .image) } label: {
                                        ZStack {
                                            Color.black.opacity(0.42)
                                            Text("+\(AttachmentGridPlan.overflow(images.count))")
                                                .font(.title.weight(.semibold)).foregroundStyle(.white)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain).clipShape(RoundedRectangle(cornerRadius: 12))
                                    .accessibilityLabel("查看全部\(images.count)张图片，从第4张开始")
                                    .accessibilityHint("打开图集，还有\(images.count - 4)张图片")
                                }
                            }.accessibilityHint(covered ? "" : "打开图集")
                    }
                }
            }
            ForEach(items.filter { $0.kind != .image }) { item in
                if item.isRemote {
                    remoteRow(item)
                } else {
                    fileCard(item)
                }
            }
        }
        .modifier(AttachmentInteractionHost(interaction: interaction, scope: scope,
            accountScope: imageRatioScope))
    }

    private func imageTile(_ item: HistoryAttachment, tile: Bool) -> some View {
        InlineImageView(raw: item.path, baseURL: baseURL, sessionID: sessionID,
            ratio: imageRatios.ratio(for: item.path), onTap: { _ in start(item, .image) },
            ratioScope: imageRatioScope, tile: tile, authorization: authorization)
            .overlay(alignment: .topLeading) {
                if interaction.state.failure?.ticket.itemID == item.id {
                    Button("重试打开") { start(item, .image) }
                        .font(.caption).padding(8).frame(minHeight: 44)
                        .background(.regularMaterial, in: Capsule())
                }
            }
    }

    private func start(_ item: HistoryAttachment, _ intent: AttachmentInteractionState.Intent) {
        interaction.start(item, intent: intent, baseURL: baseURL, sessionID: sessionID,
                          images: items.filter { $0.kind == .image },
                          authorization: authorization)
    }

    private func remoteRow(_ item: HistoryAttachment) -> some View {
        let openable = Self.webURL(item.path)
        return HStack(spacing: 6) {
            Image(systemName: "link").font(.caption)
            Text(item.label).font(.caption).lineLimit(1)
            Spacer(minLength: 6)
            if openable != nil {
                Button {
                    if let url = Self.webURL(item.path) { openURL(url) }
                } label: {
                    Label("打开", systemImage: "safari")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 10)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(AppTheme.accent)
                .accessibilityLabel("在浏览器打开 \(item.label)")
            } else {
                Text("外部链接，未自动加载").font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .foregroundStyle(.secondary)
        .frame(minHeight: 44)
        .contextMenu {
            Button("复制路径", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.path }
            if openable != nil {
                Button("在浏览器打开", systemImage: "safari") {
                    if let url = Self.webURL(item.path) { openURL(url) }
                }
            }
        }
    }

    static func webURL(_ raw: String) -> URL? { ExternalLinkPolicy.openableURL(raw) }

    private func fileCard(_ item: HistoryAttachment) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Button { start(item, .preview) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: item.kind.symbol)
                            .font(.title3).foregroundStyle(AppTheme.accent)
                            .frame(width: 36, height: 36)
                            .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 8))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.label).font(.callout).lineLimit(1)
                            Text(kindLabel(item.kind)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("预览 \(item.label)")
                .disabled(interaction.state.isBusy)
                Button { start(item, .share) } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.body).foregroundStyle(AppTheme.accent)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("分享 \(item.label)")
                .disabled(interaction.state.isBusy)
            }
            if interaction.state.pending?.itemID == item.id {
                HStack(spacing: 8) {
                    if let total = interaction.state.expectedBytes, total > 0 {
                        ProgressView(value: min(1, Double(interaction.state.receivedBytes) / Double(total)))
                            .frame(maxWidth: 80)
                    } else { ProgressView().controlSize(.small) }
                    Text(AttachmentProgressPresentation.downloadText(
                        receivedBytes: interaction.state.receivedBytes,
                        expectedBytes: interaction.state.expectedBytes))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Spacer(minLength: 0)
                    Button("取消") { interaction.cancel() }.frame(minWidth: 44, minHeight: 44)
                }
            }
            failureView(item)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(AppTheme.softFill, in: RoundedRectangle(cornerRadius: 10))
        .contextMenu {
            Button("下载并分享", systemImage: "square.and.arrow.up") { start(item, .share) }
                .disabled(interaction.state.isBusy)
            Button("复制路径", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.path }
        }
    }

    @ViewBuilder private func failureView(_ item: HistoryAttachment) -> some View {
        if let failure = interaction.state.failure, failure.ticket.itemID == item.id {
            VStack(alignment: .leading, spacing: 0) {
                Text(failure.message).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                HStack(spacing: 12) {
                    Button("重试") { start(item, failure.ticket.intent) }.frame(minWidth: 44, minHeight: 44)
                    Button("关闭") { interaction.cancel() }.frame(minWidth: 44, minHeight: 44)
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func kindLabel(_ kind: AttachmentKind) -> String {
        switch kind {
        case .image: return "图片"
        case .video: return "视频"
        case .audio: return "音频"
        case .pdf: return "PDF"
        case .spreadsheet: return "表格"
        case .archive: return "压缩包"
        case .document: return "文档"
        case .other: return "文件"
        }
    }
}

struct AttachmentMediaItem: Identifiable {
    let id: String
    let rowID: String
    let image: HistoryAttachment
}

struct AttachmentMediaGrid: View {
    let items: [AttachmentMediaItem]
    let baseURL: URL
    let sessionID: String
    let accountScope: String
    let authorization: AttachmentAuthorization
    let imageRatios: ImageRatioSnapshot
    let onLocate: (String) -> Void
    @StateObject private var interaction = AttachmentInteractionController()
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(minimum: 44), spacing: 7),
              count: dynamicTypeSize.isAccessibilitySize ? 1 : 3)
    }
    private var scope: String {
        accountScope + "|" + baseURL.absoluteString + "|" + sessionID + "|media-overview"
    }
    private var images: [HistoryAttachment] { items.map(\.image) }

    var body: some View {
        LazyVGrid(columns: columns, spacing: 7) {
            ForEach(items) { media in
                InlineImageView(
                    raw: media.image.path, baseURL: baseURL, sessionID: sessionID,
                    ratio: imageRatios.ratio(for: media.image.path),
                    onTap: { _ in open(media.image) }, ratioScope: accountScope,
                    tile: true, authorization: authorization)
                    .contextMenu {
                        Button("定位到原消息", systemImage: "arrow.turn.up.left") {
                            onLocate(media.rowID)
                        }
                        Button("复制图片路径", systemImage: "doc.on.doc") {
                            UIPasteboard.general.string = media.image.path
                        }
                    }
                    .accessibilityHint("点按查看图片，长按可以定位原消息")
                    .overlay(alignment: .topLeading) {
                        if interaction.state.failure?.ticket.itemID == media.id {
                            Button("重试打开") { open(media.image) }
                                .font(.caption2).padding(6).frame(minHeight: 44)
                                .background(.regularMaterial, in: Capsule())
                        }
                    }
            }
        }
        .modifier(AttachmentInteractionHost(interaction: interaction, scope: scope,
            accountScope: accountScope))
    }

    private func open(_ item: HistoryAttachment) {
        interaction.start(item, intent: .image, baseURL: baseURL,
                          sessionID: sessionID, images: images,
                          authorization: authorization)
    }
}

private struct AttachmentQuickLook: UIViewControllerRepresentable {
    let url: URL
    let lifetime: AttachmentPresentationLifetime
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = LeasedQuickLookController()
        controller.lifetime = lifetime
        controller.dataSource = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}

private final class LeasedQuickLookController: QLPreviewController {
    var lifetime: AttachmentPresentationLifetime?
}

private struct AttachmentLifetimeKeeper: UIViewRepresentable {
    let lifetime: AttachmentPresentationLifetime
    func makeUIView(context: Context) -> LifetimeView { LifetimeView(lifetime: lifetime) }
    func updateUIView(_ uiView: LifetimeView, context: Context) {}
    final class LifetimeView: UIView {
        let lifetime: AttachmentPresentationLifetime
        init(lifetime: AttachmentPresentationLifetime) { self.lifetime = lifetime; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }
}

struct HistoryAttachmentGallery: View {
    let items: [HistoryAttachment]
    let selectedID: String
    let baseURL: URL
    let sessionID: String
    var authorization: AttachmentAuthorization = .anonymous
    var accountScope: String = ""

    var body: some View {
        ImageGallery(entries: items.map { .init(id: $0.id, title: $0.label) }, selectedID: selectedID) { entry, active in
            if let item = items.first(where: { $0.id == entry.id }) {
                HistoryAttachmentPreview(path: item.path, baseURL: baseURL, sessionID: sessionID,
                                authorization: authorization, accountScope: accountScope, isActive: active)
            }
        }
    }
}

struct HistoryAttachmentPreview: View {
    private static let maxRetainedOriginalBytes = 40 * 1024 * 1024

    let path: String
    let baseURL: URL
    let sessionID: String
    var authorization: AttachmentAuthorization = .anonymous
    var accountScope: String = ""
    var isActive = true
    var retainsOriginal = false
    var accessibilityLabel = "附件图片"
    @StateObject private var imageActions = ImageOriginalActions()
    @State private var image: UIImage?
    @State private var errorMessage: String?
    @State private var originalData: Data?
    @State private var originalTooLarge = false
    @State private var attempt = 0
    @State private var approvedExternalSource: String?

    private var sourceIdentity: String {
        "\(accountScope)|\(baseURL.absoluteString)|\(sessionID)|\(path)"
    }
    private var isExternalImage: Bool {
        guard InlineImageKind.isHTTP(path) else { return false }
        guard let policy = try? AttachmentPreviewPolicy(
            baseURL: baseURL, authorization: authorization) else { return true }
        return policy.internalFilePath(from: path) == nil
    }
    private var awaitingConsent: Bool {
        isExternalImage && approvedExternalSource != sourceIdentity
    }

    var body: some View {
        Group {
            if awaitingConsent {
                ContentUnavailableView {
                    Label("第三方图片", systemImage: "hand.tap")
                } description: {
                    Text("此图片位于其他网站。确认后仅加载当前图片，不向第三方发送实例密钥。")
                } actions: {
                    Button("加载此图片") { approvedExternalSource = sourceIdentity }
                        .frame(minHeight: 44)
                }
            } else if let image {
                ZoomableImagePage(image: image, accessibilityLabel: accessibilityLabel) {
                    saveOverlay(image)
                }
            } else if let errorMessage {
                ContentUnavailableView {
                    Label("无法预览", systemImage: "photo.badge.exclamationmark")
                } description: { Text(errorMessage) } actions: {
                    Button("重试") { attempt += 1 }.frame(minHeight: 44)
                }
            } else { ProgressView("正在读取…") }
        }
        .task(id: "\(sourceIdentity)|\(attempt)|\(isActive)|\(awaitingConsent)") {
            guard isActive, !awaitingConsent else { image = nil; return }
            await load()
        }
        .onChange(of: isActive) { _, active in if !active { retireWork() } }
        .onDisappear { retireWork(); image = nil }
        .onChange(of: sourceIdentity) { _, _ in
            imageActions.reset()
            image = nil
            errorMessage = nil
            approvedExternalSource = nil
        }
        .sheet(item: $imageActions.file) { file in
            ShareSheet(items: [file.url], lifetime: file.lifetime) {
                imageActions.clearShare()
            }
        }
        .alert(imageActions.errorTitle ?? "图片操作失败",
            isPresented: Binding(get: { imageActions.error != nil }, set: {
                if !$0 { imageActions.error = nil }
            })) {
            Button("知道了", role: .cancel) { imageActions.error = nil }
        } message: { Text(imageActions.error ?? "") }
    }

    private func load() async {
        image = nil
        errorMessage = nil
        originalData = nil
        originalTooLarge = false
        do {
            if retainsOriginal {
                let data = try await originalBytes()
                try Task.checkCancellation()
                guard !data.isEmpty else { throw AttachmentError.unsupportedPreview }
                guard let decoded = await Task.detached(priority: .userInitiated, operation: {
                    InlineImageDecoder.downsample(data, maxPixel: 1600)
                }).value else { throw AttachmentError.unsupportedPreview }
                try Task.checkCancellation()
                if data.count <= Self.maxRetainedOriginalBytes {
                    originalData = data
                } else {
                    originalTooLarge = true
                }
                image = decoded
            } else {
                image = try await RemoteImageLoader.shared.load(
                    path: path, baseURL: baseURL, sessionID: sessionID,
                    accountScope: accountScope, authorization: authorization)
            }
        } catch is CancellationError {
        } catch { if !Task.isCancelled { errorMessage = error.localizedDescription } }
    }

    private func saveOverlay(_ image: UIImage) -> some View {
        VStack(alignment: .trailing, spacing: 8) {
            ImagePreviewActions(
                saved: imageActions.saved, saving: imageActions.saving,
                sharing: imageActions.sharing,
                savedLabel: imageActions.notice ?? "已保存到相册",
                save: {
                    let cached = originalData
                    imageActions.save(displayed: image) {
                        if let cached { return cached }
                        return try? await originalBytes()
                    }
                },
                share: {
                    let cached = originalData
                    imageActions.share(name: (path as NSString).lastPathComponent) {
                        if let cached { return cached }
                        return try await originalBytes()
                    }
                })
            if let notice = imageActions.notice {
                Text(notice)
                    .font(.caption)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .accessibilityLabel(notice)
            }
            if originalTooLarge {
                Text("原图较大，保存时会重新下载")
                    .font(.caption2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
            }
        }
    }

    private func retireWork() {
        imageActions.cancelWork()
    }

    private func originalBytes() async throws -> Data {
        let policy = try AttachmentPreviewPolicy(baseURL: baseURL, authorization: authorization)
        if let internalPath = policy.internalFilePath(from: path) {
            return try await AttachmentPreviewLoader(policy: policy)
                .imageData(sessionID: sessionID, attachment: Self.uploaded(path: internalPath))
        }
        guard !InlineImageKind.hasUnsafeScheme(path) else { throw AttachmentError.unsafeURL }
        if InlineImageKind.isHTTP(path), let url = URL(string: path) {
            guard ExternalInlineImageURLPolicy.mayRequest(url) else {
                throw AttachmentError.unsafeURL
            }
            return try await RemoteImageDataLoader().data(for: url)
        }
        return try await AttachmentPreviewLoader(policy: policy)
            .imageData(sessionID: sessionID, attachment: Self.uploaded(path: path))
    }

    private static func uploaded(path: String) -> UploadedAttachment {
        let mime = AttachmentKind.mime(forPathExtension: InlineImageKind.pathExtension(path))
        return UploadedAttachment(name: (path as NSString).lastPathComponent, path: path,
            size: 0, mime: mime.isEmpty ? "image/png" : mime, isImage: true)
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    var lifetime: AttachmentPresentationLifetime? = nil
    var onFinish: () -> Void = {}
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = LeasedActivityController(activityItems: items, applicationActivities: nil)
        controller.lifetime = lifetime
        controller.completionWithItemsHandler = { _, _, _, _ in
            DispatchQueue.main.async { onFinish() }
        }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private final class LeasedActivityController: UIActivityViewController {
    var lifetime: AttachmentPresentationLifetime?
}
