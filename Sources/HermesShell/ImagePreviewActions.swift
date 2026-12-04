import SwiftUI
import UIKit
import ImageIO
import Photos
import UniformTypeIdentifiers

struct ImageGalleryEntry: Identifiable {
    let id: String
    let title: String
}

struct ImageGallery<Content: View>: View {
    private let entries: [ImageGalleryEntry]
    private let content: (ImageGalleryEntry, Bool) -> Content
    @State private var selection: ImageGallerySelection

    init(entries: [ImageGalleryEntry], selectedID: String,
         @ViewBuilder content: @escaping (ImageGalleryEntry, Bool) -> Content) {
        let initial = ImageGallerySelection(ids: entries.map(\.id), selected: selectedID)
        self.entries = initial.ids.compactMap { id in entries.first(where: { $0.id == id }) }
        self.content = content
        _selection = State(initialValue: initial)
    }

    var body: some View {
        TabView(selection: Binding(get: { selection.selected }, set: { selection.select($0) })) {
            ForEach(entries) { entry in content(entry, selection.selected == entry.id).tag(entry.id) }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .navigationTitle(entries.first(where: { $0.id == selection.selected })?.title ?? "图片")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if selection.ids.count > 1 {
                HStack {
                    Button { selection.step(-1) } label: {
                        Image(systemName: "chevron.left").frame(width: 44, height: 44)
                    }
                    .disabled(selection.index == 0).accessibilityLabel("上一张图片")
                    Spacer()
                    Text("\(selection.index + 1) / \(selection.ids.count)")
                        .font(.footnote.monospacedDigit())
                        .accessibilityLabel("第 \(selection.index + 1) 张，共 \(selection.ids.count) 张图片")
                    Spacer()
                    Button { selection.step(1) } label: {
                        Image(systemName: "chevron.right").frame(width: 44, height: 44)
                    }
                    .disabled(selection.index + 1 == selection.ids.count).accessibilityLabel("下一张图片")
                }
                .buttonStyle(.plain).padding(.horizontal, 12)
                .background(.ultraThinMaterial)
            }
        }
    }
}

struct SharedTemporaryFile: Identifiable {
    let id = UUID()
    let url: URL
    let lifetime: AttachmentPresentationLifetime
    init(url: URL) {
        self.url = url
        lifetime = AttachmentPresentationLifetime {
            AttachmentDownloadFiles.remove(url)
            let parent = url.deletingLastPathComponent()
            if parent.lastPathComponent.hasPrefix("HermesReply-") {
                try? FileManager.default.removeItem(at: parent)
            }
        }
    }
}

struct ImagePreviewActions: View {
    let saved: Bool
    let saving: Bool
    let sharing: Bool
    var savedLabel: String = "已保存到相册"
    let save: () -> Void
    let share: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: share) {
                actionIcon("square.and.arrow.up", busy: sharing)
            }
            .disabled(sharing || saving)
            .accessibilityLabel(sharing ? "正在准备原图分享" : "分享原图")
            Button(action: save) {
                actionIcon(saved ? "checkmark" : "square.and.arrow.down", busy: saving)
            }
            .disabled(saved || saving || sharing)
            .accessibilityLabel(saving ? "正在保存图片" : saved ? savedLabel : "保存原图")
        }
        .buttonStyle(.plain)
        .padding(16)
    }

    private func actionIcon(_ symbol: String, busy: Bool) -> some View {
        Group {
            if busy { ProgressView() }
            else { Image(systemName: symbol).font(.body.weight(.semibold)) }
        }
        .frame(width: 44, height: 44)
        .background(.ultraThinMaterial, in: Circle())
        .contentShape(Circle())
    }
}

@MainActor
final class ImageOriginalActions: ObservableObject {
    @Published private(set) var saved = false
    @Published private(set) var savedOriginal: Bool?
    @Published private(set) var operation: Operation?
    @Published var file: SharedTemporaryFile?
    @Published private(set) var notice: String?
    @Published var error: String?
    @Published private(set) var errorTitle: String?
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0

    enum Operation: Equatable {
        case saving
        case sharing
    }

    private enum Completion {
        case saved(original: Bool)
        case shared(SharedTemporaryFile)
    }

    var saving: Bool { operation == .saving }
    var sharing: Bool { operation == .sharing }

    deinit { task?.cancel() }

    func save(displayed: UIImage, loadOriginal: @escaping @MainActor () async -> Data?) {
        guard !saved else { return }
        start(operation: .saving) {
            var permission = PHPhotoLibrary.authorizationStatus(for: .addOnly)
            if permission == .notDetermined {
                permission = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            }
            try Task.checkCancellation()
            guard permission == .authorized || permission == .limited else {
                throw NSError(domain: "HermesPhotoSave", code: 1,
                    userInfo: [NSLocalizedDescriptionKey:
                        "没有添加到相册的权限，请在系统设置中允许 Hermes 添加照片后重试。"])
            }
            let original = await loadOriginal()
            try Task.checkCancellation()
            let savedOriginal = original.map { !$0.isEmpty } ?? false
            try await PHPhotoLibrary.shared().performChanges {
                guard savedOriginal, let original else {
                    PHAssetChangeRequest.creationRequestForAsset(from: displayed)
                    return
                }
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.uniformTypeIdentifier =
                    Self.uniformTypeIdentifier(for: original) ?? "public.image"
                request.addResource(with: .photo, data: original, options: options)
            }
            return .saved(original: savedOriginal)
        }
    }

    func share(name: String, load: @escaping @MainActor () async throws -> Data) {
        start(operation: .sharing) {
            let data = try await load()
            try Task.checkCancellation()
            let writer = Task.detached(priority: .utility) { try Self.stage(data, name: name) }
            let url = try await withTaskCancellationHandler(operation: { try await writer.value },
                                                            onCancel: { writer.cancel() })
            try Task.checkCancellation()
            return .shared(SharedTemporaryFile(url: url))
        }
    }

    func clearShare() {
        file = nil
    }

    func cancelWork() {
        generation &+= 1
        task?.cancel()
        task = nil
        operation = nil
    }

    func reset() {
        cancelWork()
        file = nil
        saved = false
        savedOriginal = nil
        notice = nil
        error = nil
        errorTitle = nil
    }

    private func start(operation next: Operation,
                       work: @escaping @MainActor () async throws -> Completion) {
        guard task == nil, file == nil else { return }
        generation &+= 1
        let token = generation
        operation = next
        error = nil
        errorTitle = nil
        notice = nil
        savedOriginal = nil
        task = Task { [weak self] in
            do {
                let completion = try await work()
                guard let self, token == self.generation else {
                    if case .shared(let staged) = completion {
                        withExtendedLifetime(staged.lifetime) {}
                    }
                    return
                }
                switch completion {
                case .saved(let original):
                    saved = true
                    savedOriginal = original
                    notice = ImageSaveDisclosure.text(savedOriginal: original)
                    UIAccessibility.post(notification: .announcement, argument: notice)
                case .shared(let staged):
                    file = staged
                }
            } catch is CancellationError {
            } catch {
                if let self, token == self.generation, !Task.isCancelled {
                    self.error = error.localizedDescription
                    self.errorTitle = next == .saving ? "未能保存图片" : "未能分享原图"
                }
            }
            if let self, token == self.generation {
                self.operation = nil
                self.task = nil
            }
        }
    }

    nonisolated private static func uniformTypeIdentifier(for data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(
                  data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) else { return nil }
        return type as String
    }

    nonisolated private static func stage(_ data: Data, name: String) throws -> URL {
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithData(data as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source),
              let ext = UTType(type as String)?.preferredFilenameExtension else {
            throw AttachmentError.unsupportedPreview
        }
        let raw = ((name as NSString).lastPathComponent as NSString).deletingPathExtension
        let stem = String(raw.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !"/\\:".unicodeScalars.contains($0)
        }.map(String.init).joined().prefix(60))
        let leaf = (stem.isEmpty ? "图片" : stem) + "." + ext
        let url = try AttachmentDownloadFiles.createDestination(leaf: leaf)
        do {
            try data.write(to: url, options: .atomic)
            try Task.checkCancellation()
            return url
        } catch { AttachmentDownloadFiles.remove(url); throw error }
    }
}
