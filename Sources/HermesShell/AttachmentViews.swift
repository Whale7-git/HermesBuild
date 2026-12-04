import AVFoundation
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import ImageIO
import UIKit
import PhotosUI
import _PhotosUI_SwiftUI

enum AttachmentPhotoSaveCopy {
    static func notice(savedOriginal: Bool) -> String {
        let saveNotice = savedOriginal ? "原图已保存到相册" : "已保存预览图到相册"
        return saveNotice
    }
}

private enum AttachmentPhotoImportError: LocalizedError {
    case notImage, dimensionsTooLarge
    var errorDescription: String? {
        switch self {
        case .notImage: "只能从相册导入图片"
        case .dimensionsTooLarge: "图片尺寸过大，无法导入"}
    }
}

@MainActor final class AttachmentComposerModel: ObservableObject {
    private struct ImportedAttachment: Sendable {
        let name: String
        let mime: String
        let data: Data
    }
    @Published private(set) var batch: AttachmentBatch
    @Published private(set) var isImporting = false
    @Published private(set) var editingID: UUID?
    @Published var errorMessage: String?
    @Published private(set) var draftRecoveryUnreadable = false
    @Published private(set) var lastPersistenceResult: LocalStoreWriteResult?
    let previewLoader: AttachmentPreviewLoader?
    private let draftStore: ChatDraftStore
    private let onPersistenceResult: (LocalStoreWriteResult) -> Void
    private var importTask: Task<Void, Never>?
    private var importGeneration = UUID()
    var mayPersistDraft: () -> Bool = { true }

    init(api: GatewayBackend, sessionID: String, draftStore: ChatDraftStore, onPersistenceResult: @escaping (LocalStoreWriteResult) -> Void = { _ in }) {
        self.previewLoader = (try? AttachmentPreviewPolicy(baseURL: api.gatewayBaseURL, authorization: api.attachmentPreviewAuthorization)).map { AttachmentPreviewLoader(policy: $0) }
        self.batch = AttachmentBatch(sessionID: sessionID)
        self.draftStore = draftStore
        self.onPersistenceResult = onPersistenceResult
        restorePersistedDraft()
    }
    deinit { importTask?.cancel() }
    var isEditing: Bool { editingID != nil }
    var canSend: Bool { !isImporting && !isEditing && !draftRecoveryUnreadable }

    func detachPresentation() {
        importGeneration = UUID()
        importTask?.cancel()
        importTask = nil
        isImporting = false
        editingID = nil
    }
    func consumeAdmittedIDs(_ ids: Set<UUID>) {
        guard mayPersistDraft(), !ids.isEmpty else { return }
        for id in batch.items.map(\.id).filter(ids.contains) { batch.remove(id) }
    }
    func consumeSettledPaths(_ paths: Set<String>) {
        guard mayPersistDraft() else { return }
        let ids = batch.items.compactMap { item -> UUID? in
            guard case .ready(let uploaded) = item.state, paths.contains(uploaded.path) else { return nil }
            return item.id}
        guard !ids.isEmpty else { return }
        for id in ids { batch.remove(id) }
        persist()
        errorMessage = nil
    }
    private func addDraft(name: String, mime: String, data: Data) throws {
        guard mayPersistDraft() else { throw AttachmentError.invalidMetadata }
        _ = try batch.append(name: name, mime: mime, data: data)
        persist()
    }
    private func reportPersistence(_ result: LocalStoreWriteResult) {
        lastPersistenceResult = result
        onPersistenceResult(result)
    }
    func retryDraftPersistence() {
        guard !draftRecoveryUnreadable, mayPersistDraft(), !isImporting, !isEditing else { return }
        persist()
    }
    private func persist() {
        guard mayPersistDraft(), !draftRecoveryUnreadable else { return }
        let value = batch.persistedValue
        guard !value.items.isEmpty else {
            reportPersistence(draftStore.saveAttachmentDraft(nil))
            return}
        guard let data = try? JSONEncoder().encode(value) else {
            reportPersistence(.failed(.encoding))
            return}
        guard draftStore.attachmentDraftFits(data) else {
            errorMessage = "附件总大小已接近上限，无法保存草稿；发送成功前请勿关闭此页面。"
            reportPersistence(.failed(.payloadTooLarge))
            return}
        reportPersistence(draftStore.saveAttachmentDraft(data))
    }
    private func restorePersistedDraft() {
        draftRecoveryUnreadable = true
        let loaded = draftStore.loadAttachmentDraft()
        if loaded.result.failure != nil {
            errorMessage = "草稿附件暂不可读，原数据已保留。请重试恢复，或明确放弃本地附件草稿。"
            reportPersistence(loaded.result)
            return}
        guard let data = loaded.value else {
            draftRecoveryUnreadable = false
            errorMessage = nil
            return}
        guard let value = try? JSONDecoder().decode(PersistedAttachmentBatch.self, from: data) else {
            errorMessage = "草稿附件数据已损坏，原数据已保留。请重试恢复，或明确放弃本地附件草稿。"
            reportPersistence(.failed(.corruptFile))
            return}
        do {
            try batch.restorePersisted(value)
            draftRecoveryUnreadable = false
            errorMessage = nil
            persist()
            if batch.restoreSizeMismatches > 0 { errorMessage = "已有附件的服务器大小与原始文件不同，已保留已上传引用；请检查附件内容。" } else if batch.items.contains(where: { if case .ready = $0.state { true } else { false } }) { errorMessage = "部分附件已上传但未确认发送；丢弃草稿后，服务器上的副本可能仍保留。" }
        } catch {
            errorMessage = "草稿附件无法恢复：\(error.localizedDescription)"
            reportPersistence(.failed(.corruptFile))}
    }
    func retryDraftRecovery() {
        guard draftRecoveryUnreadable, mayPersistDraft(), !isImporting, !isEditing else { return }
        restorePersistedDraft()
    }
    func discardUnreadableDraft() {
        guard draftRecoveryUnreadable, mayPersistDraft(), !isImporting, !isEditing else { return }
        let result = draftStore.saveAttachmentDraft(nil)
        reportPersistence(result)
        guard result.succeeded else {
            errorMessage = "未能删除本地附件草稿，原数据已保留。"
            return}
        draftRecoveryUnreadable = false
        batch.reset(sessionID: batch.sessionID)
        errorMessage = nil
    }

    func importFiles(_ result: Result<[URL], Error>) {
        let urls: [URL]
        do { urls = try result.get() } catch {
            if (error as NSError).code != NSUserCancelledError { errorMessage = error.localizedDescription }
            return}
        runImport(urls) { url in
            let data = try await Task.detached(priority: .userInitiated) { try AttachmentFileImport.read(url) }.value
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            return ImportedAttachment(name: url.lastPathComponent, mime: mime, data: data)}
    }
    func importPhotos(_ items: [PhotosPickerItem]) {
        runImport(items) { item in
            guard item.supportedContentTypes.contains(where: { $0.conforms(to: .image) }) else { throw AttachmentPhotoImportError.notImage }
            guard let data = try await item.loadTransferable(type: Data.self), !data.isEmpty else { return nil }
            let oversized = await Task.detached(priority: .userInitiated) { Self.exceedsPixelLimit(data) }.value
            guard !oversized else { throw AttachmentPhotoImportError.dimensionsTooLarge }
            let type = item.supportedContentTypes.first
            let ext = type?.preferredFilenameExtension ?? "bin"
            return ImportedAttachment(name: "photo-\(UUID().uuidString.prefix(8)).\(ext)", mime: type?.preferredMIMEType ?? "application/octet-stream", data: data)}
    }
    private func runImport<T>(_ values: [T], load: @escaping @MainActor (T) async throws -> ImportedAttachment?) {
        guard let session = beginImport(count: values.count) else { return }
        importTask = Task { [weak self] in
            for value in values {
                do {
                    guard let imported = try await load(value) else { continue }
                    try Task.checkCancellation()
                    guard let self, self.importGeneration == session.generation, self.batch.sessionID == session.sessionID else { return }
                    try self.addDraft(name: imported.name, mime: imported.mime, data: imported.data)
                } catch is CancellationError { break } catch {
                    guard let self, self.importGeneration == session.generation else { return }
                    self.errorMessage = error.localizedDescription}}
            self?.finishImport(generation: session.generation)}
    }
    private func beginImport(count: Int) -> (generation: UUID, sessionID: String)? {
        guard !isImporting, !draftRecoveryUnreadable, count > 0 else { return nil }
        guard count + batch.items.count <= batch.maxCount else {
            errorMessage = "最多添加 \(batch.maxCount) 个附件"
            return nil}
        isImporting = true
        return (importGeneration, batch.sessionID)
    }
    private func finishImport(generation: UUID) {
        guard importGeneration == generation else { return }
        isImporting = false
        importTask = nil
    }
    func importCameraImage(_ data: Data?) {
        guard !isImporting, !draftRecoveryUnreadable, let data, !data.isEmpty else { return }
        guard batch.items.count < batch.maxCount else {
            errorMessage = "最多添加 \(batch.maxCount) 个附件"
            return}
        guard !Self.exceedsPixelLimit(data) else {
            errorMessage = AttachmentPhotoImportError.dimensionsTooLarge.localizedDescription
            return}
        do { try addDraft(name: "photo-\(UUID().uuidString.prefix(8)).jpg", mime: "image/jpeg", data: data) } catch { errorMessage = error.localizedDescription }
    }
    nonisolated static func exceedsPixelLimit(_ data: Data) -> Bool { exceedsPixelLimit(CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)) }
    nonisolated private static func exceedsPixelLimit(_ source: CGImageSource?) -> Bool {
        guard let source, let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any], let width = properties[kCGImagePropertyPixelWidth] as? NSNumber, let height = properties[kCGImagePropertyPixelHeight] as? NSNumber, width.doubleValue > 0, height.doubleValue > 0 else { return false }
        return width.doubleValue * height.doubleValue > 100_000_000
    }
    func retry(_ id: UUID) {
        guard mayPersistDraft(), !draftRecoveryUnreadable else { return }
        do {
            try batch.requeue(id)
            persist()
        } catch { errorMessage = error.localizedDescription }
    }
    func remove(_ id: UUID) {
        guard mayPersistDraft(), !draftRecoveryUnreadable else { return }
        if let draft = batch.items.first(where: { $0.id == id }) {
            switch draft.state {
            case .ready: errorMessage = "已从本机移除。服务器上的副本可能仍保留。"
            case .uploading: errorMessage = "正在取消上传。如果文件已被接收，服务器上可能仍有副本。"
            case .queued, .failed: break}}
        batch.remove(id)
        persist()
    }
    func beginEditing(_ id: UUID) async -> AttachmentEditSelection? {
        guard !isEditing, !isImporting, !draftRecoveryUnreadable, mayPersistDraft(), let draft = batch.items.first(where: { $0.id == id }), AttachmentPreviewPolicy.rasterMIMEs.contains(draft.mime.lowercased()) else { return nil }
        editingID = id
        let generation = importGeneration
        let sessionID = batch.sessionID
        var openedEditor = false
        defer { if !openedEditor, editingID == id, importGeneration == generation { editingID = nil } }
        var data = draft.data
        if data.isEmpty {
            guard let previewLoader, case .ready(let uploaded) = draft.state else {
                errorMessage = "原图暂时不可用，无法继续编辑。"
                return nil}
            do { data = try await previewLoader.imageData(sessionID: sessionID, attachment: uploaded) } catch {
                guard editingID == id, importGeneration == generation, mayPersistDraft() else { return nil }
                errorMessage = "读取原图失败：\(error.localizedDescription)"
                return nil}}
        guard !Task.isCancelled, editingID == id, importGeneration == generation, batch.sessionID == sessionID, mayPersistDraft() else { return nil }
        guard !data.isEmpty else {
            errorMessage = "原图暂时不可用，无法继续编辑。"
            return nil}
        guard !Self.exceedsPixelLimit(data) else {
            errorMessage = AttachmentPhotoImportError.dimensionsTooLarge.localizedDescription
            return nil}
        openedEditor = true
        return AttachmentEditSelection(id: id, sessionID: sessionID, generation: generation, name: draft.name, data: data)
    }
    func saveEdit(_ selection: AttachmentEditSelection, data: Data) throws {
        guard editingID == selection.id, importGeneration == selection.generation, batch.sessionID == selection.sessionID, !draftRecoveryUnreadable, mayPersistDraft() else { throw AttachmentError.invalidMetadata }
        let stem = String((selection.name as NSString).deletingPathExtension.prefix(80))
        let name = (stem.isEmpty ? "image" : stem) + "-edited-" + UUID().uuidString.prefix(8) + ".jpg"
        try batch.replace(selection.id, name: name, mime: "image/jpeg", data: data)
        persist()
    }
    func cancelEditing() { editingID = nil }
}

struct AttachmentComposerBar: View {
    @ObservedObject var model: AttachmentComposerModel
    var isLocked = false
    var launchPicker = 0
    var onLaunchPickerReset: () -> Void = {}
    var launchPickerIntent: HomeAttachmentIntent?
    var onLaunchPickerPresented: (HomeAttachmentIntent) -> Void = { _ in }
    var onLaunchPickerFinished: (HomeAttachmentIntent) -> Void = { _ in }
    @State private var askAttachmentSource = false
    @State private var confirmDiscardUnreadable = false
    @State private var choosingFiles = false
    @State private var choosingPhotos = false
    @State private var choosingCamera = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var preview: PreviewSelection?
    @State private var editing: AttachmentEditSelection?
    private struct PreviewSelection: Identifiable {
        let id = UUID()
        let attachment: UploadedAttachment
        let sessionID: String
        let images: [UploadedAttachment]
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                askAttachmentSource = true
            } label: {
                Image(systemName: "paperclip").font(.body.weight(.medium)).foregroundStyle(model.batch.items.isEmpty ? Color.secondary : AppTheme.accent).frame(width: 44, height: 44).contentShape(Circle())
            }.accessibilityLabel("添加附件").accessibilityHint("选择照片、拍照或文件").disabled(isLocked || model.draftRecoveryUnreadable || model.isImporting || model.batch.items.count >= model.batch.maxCount)
            if model.isImporting { ProgressView("正在读取附件…").font(.caption) }
            if !model.batch.items.isEmpty {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(model.batch.items) { draft in
                            AttachmentChip(
                                draft: draft, isLocked: isLocked, remove: { model.remove(draft.id) }, retry: { model.retry(draft.id) }, edit: { Task { editing = await model.beginEditing(draft.id) } },
                                preview: { attachment in
                                    guard model.previewLoader != nil else { return }
                                    var images = model.batch.items.compactMap {
                                        if case .ready(let value) = $0.state, value.isImage { return value }
                                        return nil}
                                    if !images.contains(where: { $0.path == attachment.path }) { images.append(attachment) }
                                    preview = PreviewSelection(attachment: attachment, sessionID: model.batch.sessionID, images: images)
                                })}}}}
            if let error = model.errorMessage {
                HStack(alignment: .top) {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    Spacer(minLength: 4)
                    if !model.draftRecoveryUnreadable { Button("关闭", systemImage: "xmark") { model.errorMessage = nil }.labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44) }}}
            if model.lastPersistenceResult?.failure != nil && !model.draftRecoveryUnreadable {
                HStack {
                    Text("附件草稿尚未保存").font(.caption).foregroundStyle(AppTheme.warning)
                    Spacer()
                    Button("重新保存") { model.retryDraftPersistence() }.font(.caption).disabled(isLocked || model.isImporting || model.isEditing)
                }.padding(.vertical, 4)}
            if model.draftRecoveryUnreadable {
                HStack {
                    Button("重试恢复") { model.retryDraftRecovery() }
                    Spacer()
                    Button("放弃本地草稿", role: .destructive) { confirmDiscardUnreadable = true }
                }.font(.caption).disabled(isLocked)}
        }.confirmationDialog("放弃无法读取的本地附件草稿？", isPresented: $confirmDiscardUnreadable, titleVisibility: .visible) {
            Button("放弃本地草稿", role: .destructive) { model.discardUnreadableDraft() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("此操作仅删除本地附件草稿，无法确认服务器上是否还保留文件。")
        }.onChange(of: launchPicker, initial: true) { _, trigger in if trigger > 0 && !isLocked && !model.draftRecoveryUnreadable && !model.isImporting { askAttachmentSource = true } }.onChange(of: askAttachmentSource, initial: true) { _, presenting in
            guard let intent = launchPickerIntent else { return }
            if presenting {
                onLaunchPickerPresented(intent)
            } else {
                onLaunchPickerFinished(intent)
                onLaunchPickerReset()}
        }.confirmationDialog("添加附件", isPresented: $askAttachmentSource, titleVisibility: .visible) {
            Button("从相册选择", systemImage: "photo.on.rectangle") { choosingPhotos = true }
            if CameraPicker.isAvailable { Button("拍照", systemImage: "camera") { openCamera() } }
            Button("选择文件", systemImage: "folder") { choosingFiles = true }
            Button("取消", role: .cancel) {}
        }.fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in if !isLocked { model.importFiles(result) } }.photosPicker(isPresented: $choosingPhotos, selection: $photoItems, maxSelectionCount: max(1, model.batch.maxCount - model.batch.items.count), matching: .images).onChange(of: photoItems) { _, newItems in
            guard !newItems.isEmpty else { return }
            if !isLocked { model.importPhotos(newItems) }
            photoItems = []
        }.fullScreenCover(isPresented: $choosingCamera) {
            CameraPicker { data in
                choosingCamera = false
                if !isLocked { model.importCameraImage(data) }}
        }.sheet(item: $preview) { attachmentPreview($0) }.fullScreenCover(item: $editing, onDismiss: { model.cancelEditing() }) { item in
            AttachmentImageEditor(
                selection: item, onCancel: { editing = nil },
                onSave: { data in
                    guard !isLocked else { throw AttachmentError.invalidMetadata }
                    try model.saveEdit(item, data: data)
                    editing = nil
                })
        }.onChange(of: model.isEditing) { _, active in if !active { editing = nil } }.onChange(of: isLocked) { _, locked in
            if locked, editing != nil {
                model.cancelEditing()
                editing = nil}}
    }
    private func openCamera() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .denied, .restricted: model.errorMessage = "无法使用相机，请在系统设置中允许 Hermes 访问相机"
        default: choosingCamera = true}
    }
    private func attachmentPreview(_ item: PreviewSelection) -> some View {
        NavigationStack {
            Group {
                if let loader = model.previewLoader {
                    ImageGallery(entries: item.images.map { .init(id: $0.path, title: $0.name) }, selectedID: item.attachment.path) { entry, active in if let attachment = item.images.first(where: { $0.path == entry.id }) { HistoryAttachmentPreview(path: attachment.path, baseURL: loader.policy.baseURL, sessionID: item.sessionID, authorization: loader.policy.authorization, isActive: active, retainsOriginal: true, accessibilityLabel: attachment.name) } }
                } else {
                    ContentUnavailableView {
                        Label("无法预览", systemImage: "photo.badge.exclamationmark")
                    } description: {
                        Text("当前实例的附件地址不合法，已禁用图片预览。")}}
            }.navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { preview = nil } } }}
    }
}

private struct AttachmentChip: View {
    let draft: AttachmentDraft
    let isLocked: Bool
    let remove: () -> Void
    let retry: () -> Void
    let edit: () -> Void
    let preview: (UploadedAttachment) -> Void
    private var previewable: UploadedAttachment? {
        guard case .ready(let attachment) = draft.state, attachment.isImage, AttachmentPreviewPolicy.rasterMIMEs.contains(attachment.mime.lowercased()) else { return nil }
        return attachment
    }
    var body: some View {
        HStack(alignment: .top, spacing: 4) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Image(systemName: draft.mime.hasPrefix("image/") ? "photo" : "doc")
                    Text(draft.name).font(.callout).lineLimit(1).frame(maxWidth: 180, alignment: .leading)}
                Text(ByteCountFormatter.string(fromByteCount: Int64(draft.byteCount), countStyle: .file)).font(.caption).foregroundStyle(.secondary)
                status
            }.frame(maxWidth: 200, alignment: .leading).contentShape(Rectangle()).onTapGesture { if let attachment = previewable { preview(attachment) } }.modifier(AttachmentPreviewAccessibility(name: draft.name, enabled: previewable != nil, activate: { if let attachment = previewable { preview(attachment) } }))
            if AttachmentPreviewPolicy.rasterMIMEs.contains(draft.mime.lowercased()) { Button(action: edit) { Image(systemName: "pencil.tip.crop.circle").frame(width: 44, height: 44).contentShape(Rectangle()) }.buttonStyle(.plain).disabled(isLocked).accessibilityLabel("编辑图片 \(draft.name)") }
            Button(action: remove) { Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44).contentShape(Rectangle()) }.buttonStyle(.plain).disabled(isLocked).accessibilityLabel("移除附件 \(draft.name)")
        }.padding(.horizontal, 10).padding(.bottom, 8).background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }
    @ViewBuilder private var status: some View {
        switch draft.state {
        case .queued: Text(draft.reuploading ? "编辑版将在发送时上传" : "发送时上传").font(.caption)
        case .uploading(let fraction):
            VStack(alignment: .leading, spacing: 2) {
                if fraction > 0 { ProgressView(value: fraction).frame(width: 140) } else { ProgressView().controlSize(.small) }
                Text(AttachmentProgressPresentation.text(for: AttachmentTransferProgress(receivedBytes: Int(fraction * 100), expectedBytes: 100)) ?? "正在上传…").font(.caption)
            }.accessibilityLabel("正在上传 \(draft.name)，已完成 \(Int(fraction * 100))%")
        case .ready: Label("已上传 · 待发送", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
        case .failed(let message):
            Text(draft.reuploading ? "编辑版上传失败：\(message)" : message).font(.caption).foregroundStyle(.red).lineLimit(3).frame(maxWidth: 200, alignment: .leading)
            Button("下次发送时重试", action: retry).frame(minHeight: 44).disabled(isLocked).accessibilityLabel("下次发送时重试上传 \(draft.name)")}
    }
}

private struct AttachmentPreviewAccessibility: ViewModifier {
    let name: String
    let enabled: Bool
    let activate: () -> Void
    @ViewBuilder func body(content: Content) -> some View { if enabled { content.accessibilityElement(children: .ignore).accessibilityLabel("附件 \(name)，已上传，轻点预览").accessibilityAddTraits(.isButton).accessibilityAction { activate() } } else { content } }
}

private struct CameraPicker: UIViewControllerRepresentable {
    static var isAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }
    let onCapture: (Data?) -> Void
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.allowsEditing = false
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onCapture: onCapture) }
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let onCapture: (Data?) -> Void
        private var finished = false
        init(onCapture: @escaping (Data?) -> Void) { self.onCapture = onCapture }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            guard !finished else { return }
            finished = true
            onCapture((info[.originalImage] as? UIImage).flatMap { cameraJPEGData(from: $0) })}
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            guard !finished else { return }
            finished = true
            onCapture(nil)}
    }
}

private func cameraJPEGData(from image: UIImage, maxLongEdge: CGFloat = 2048, quality: CGFloat = 0.9) -> Data? {
    let longEdge = max(image.size.width, image.size.height)
    let target: UIImage
    if longEdge > maxLongEdge, longEdge > 0 {
        let scale = maxLongEdge / longEdge
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        target = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    } else {
        target = image
    }
    return target.jpegData(compressionQuality: quality)
}
