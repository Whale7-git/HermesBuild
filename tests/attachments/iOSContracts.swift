import Foundation
import SwiftUI

@MainActor func verifyAttachmentUIBoundary(api: GatewayBackend, attachment: UploadedAttachment) throws {
    let model = AttachmentComposerModel(
        api: api, sessionID: "s",
        draftStore: ChatDraftStore(instanceID: "test", accountScope: "test", sessionID: "s"))
    let _: Bool = model.canSend
    let _: [UploadedAttachment] = try model.batch.payload(for: "s")
    let _: AttachmentComposerBar = AttachmentComposerBar(model:model, isLocked:false)
    let loader = AttachmentPreviewLoader(policy:try AttachmentPreviewPolicy(baseURL:api.gatewayBaseURL))
    let _: SecureAttachmentPreview = SecureAttachmentPreview(attachment:attachment, sessionID:"s", loader:loader)
    // History attachment strip: images get fixed-height thumbnails, files get cards.
    let strip = AttachmentStrip(paths:["/state/a.png","/state/文档.pdf"], name:"m", baseURL:api.gatewayBaseURL, sessionID:"s")
    let _: AttachmentStrip = strip
    let _: [HistoryAttachment] = HistoryAttachment.parse(["/state/a.png","https://tracker.invalid/x.png"], baseURL:api.gatewayBaseURL)
    // File download path for Quick Look / Share, independent of raster MIME.
    let downloader = AttachmentFileDownloader(policy:try AttachmentPreviewPolicy(baseURL:api.gatewayBaseURL))
    let _ = downloader
}
