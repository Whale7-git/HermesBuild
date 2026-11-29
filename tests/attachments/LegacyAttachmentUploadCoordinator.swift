import Foundation

/// Historical composer uploader retained for attachment migration and regression fixtures.
@MainActor final class AttachmentUploadCoordinator {
    /// 第三个参数报上传进度（0...1）。实现方按需转成 `batch.progress`。
    /// 进度回调必须 `@escaping`：上传实现在 `URLSession` 的 delegate 线程上
    /// 回调它，生命周期超出闭包体，非逃逸会在 Release 编译报
    /// `escaping closure captures non-escaping parameter`。
    typealias Upload = @MainActor (String, AttachmentDraft,
                                   @escaping @MainActor (Double) -> Void) async throws -> UploadedAttachment
    private(set) var batch: AttachmentBatch
    /// Durable mutation callback; progress is purely presentational.
    var onChange: (@MainActor (AttachmentBatch) -> Void)?
    var onProgress: (@MainActor (AttachmentBatch) -> Void)?
    private let upload: Upload
    /// Only two multipart bodies may be built/sent concurrently. Eight large
    /// drafts already consume the composer byte budget; eight parallel uploads
    /// could double it in transport buffers and overwhelm a weak network.
    private let maxConcurrentUploads = 2
    /// Bytes retained by requests that have not completed transport teardown.
    /// A large upload may occupy the full byte budget by itself.
    private let maxInFlightBytes = 24 * 1024 * 1024
    private var waiting: [UUID] = []
    private var preparationID: UUID?
    private var tasks: [UUID: (attempt: UUID, byteCount: Int, task: Task<Void, Never>)] = [:]
    init(sessionID: String, upload: @escaping Upload) {
        self.batch = AttachmentBatch(sessionID:sessionID)
        self.upload = upload
    }
    deinit {
        for value in tasks.values { value.task.cancel() }
    }
    /// Draft selection is local only. No gateway file is created until send.
    @discardableResult func add(name: String, mime: String, data: Data) throws -> UUID {
        guard !data.isEmpty else { throw AttachmentError.invalidMetadata }
        let id = try batch.append(name:name, mime:mime, data:data)
        onChange?(batch)
        return id
    }
    /// UI retry just re-arms the draft. It must not eagerly upload a file that
    /// the user may delete or abandon before sending.
    func retry(_ id: UUID) throws {
        guard let draft = batch.items.first(where: { $0.id == id }) else {
            throw AttachmentError.invalidMetadata
        }
        if case .failed = draft.state { try batch.requeue(id) }
        else if case .queued = draft.state { return }
        else { throw AttachmentError.invalidMetadata }
        onChange?(batch)
    }
    /// The only entry point for upload transport. A failed or cancelled attempt
    /// never submits a chat POST; ready file references survive an upload retry.
    func prepareForSend(sessionID: String) async throws -> [UploadedAttachment] {
        guard batch.sessionID == sessionID, preparationID == nil else {
            throw AttachmentError.invalidMetadata
        }
        let preparation = UUID()
        preparationID = preparation
        defer {
            if preparationID == preparation {
                if Task.isCancelled { cancelUploads() }
                else { preparationID = nil }
            }
        }
        for draft in batch.items {
            if case .failed = draft.state { try batch.requeue(draft.id) }
            if draft.canResumeUpload && !waiting.contains(draft.id) {
                waiting.append(draft.id)
            }
        }
        startQueuedIfPossible()
        let deadline = Date().addingTimeInterval(135)
        while true {
            try Task.checkCancellation()
            guard preparationID == preparation, batch.sessionID == sessionID else {
                throw CancellationError()
            }
            if batch.canSend { return try batch.payload(for: sessionID) }
            if batch.items.contains(where: { if case .failed = $0.state { return true }; return false }) {
                throw AttachmentError.uploadFailed
            }
            if Date() > deadline {
                cancelUploads()
                throw URLError(.timedOut)
            }
            try await Task.sleep(nanoseconds: 80_000_000)
        }
    }
    /// Leave durable bytes queued after navigation/cancellation; late callbacks
    /// cannot make old attempts ready or overwrite another conversation.
    func cancelUploads() {
        preparationID = nil
        cancelUploadTransports()
    }

    private func cancelUploadTransports() {
        for task in tasks.values { task.task.cancel() }
        waiting.removeAll()
        if batch.suspendUploading() { onChange?(batch) }
    }
    private func startQueuedIfPossible() {
        while tasks.count < maxConcurrentUploads, !waiting.isEmpty {
            let id = waiting[0]
            // A replacement can share an ID with a still-in-flight cancelled
            // transport. Never overwrite its task record or its memory charge.
            guard tasks[id] == nil else { break }
            guard let draft = batch.items.first(where: { $0.id == id }) else {
                waiting.removeFirst()
                continue
            }
            let occupied = tasks.values.reduce(0) { $0 + $1.byteCount }
            guard draft.byteCount <= maxInFlightBytes - occupied else { break }
            waiting.removeFirst()
            let attempt: UUID
            do { attempt = try batch.begin(id) } catch { continue }
            let sessionID = batch.sessionID
            onChange?(batch)
            let task = Task { [weak self, upload] in
                do {
                    let attachment = try await upload(sessionID, draft) { [weak self] fraction in
                        guard let self,
                              self.batch.progress(id, attempt: attempt, fraction: fraction) else { return }
                        self.onProgress?(self.batch)
                    }
                    try Task.checkCancellation()
                    if let self, self.batch.complete(id, attempt: attempt, attachment: attachment) {
                        self.onChange?(self.batch)
                    }
                } catch {
                    if !(error is CancellationError || Task.isCancelled),
                       let self, self.batch.fail(id, attempt: attempt, message: error.localizedDescription) {
                        self.onChange?(self.batch)
                        // Keep the original preparation owner long enough to
                        // observe failure instead of swallowing it as cancellation.
                        self.cancelUploadTransports()
                    }
                }
                // A cancelled/removed request cannot reclaim a slot or
                // mutate the batch of a subsequent session.
                if let self, self.tasks[id]?.attempt == attempt {
                    self.tasks.removeValue(forKey: id)
                    self.startQueuedIfPossible()
                }
            }
            tasks[id] = (attempt, draft.byteCount, task)
        }
    }
    func replace(_ id: UUID, name: String, mime: String, data: Data) throws {
        try batch.replace(id, name: name, mime: mime, data: data)
        waiting.removeAll { $0 == id }
        // A cancelled URLSession may still be in flight until its completion.
        // Keep its slot occupied and queue the replacement after it exits.
        if let old = tasks[id] {
            old.task.cancel()
        }
        // Editing a draft must not issue a new upload before send.
        onChange?(batch)
    }
    func remove(_ id: UUID) {
        waiting.removeAll { $0 == id }
        // Cancellation is asynchronous; do not free a slot before the old
        // transport finishes, or the effective in-flight cap is bypassed.
        tasks[id]?.task.cancel()
        batch.remove(id)
        startQueuedIfPossible()
        onChange?(batch)
    }
    func reset(sessionID: String) {
        preparationID = nil
        for value in tasks.values { value.task.cancel() }
        // Old-session requests continue to occupy slots until they exit.
        // A new session must not exceed the shared transport budget.
        waiting.removeAll()
        batch.reset(sessionID: sessionID)
        onChange?(batch)
    }
    /// P1：恢复一批已在服务端的附件引用（编辑队列项时调用）。
    /// 见 `AttachmentBatch.restoreReady` 的语义说明。
    func restoreReady(_ payloads: [ChatAttachmentPayload]) {
        batch.restoreReady(payloads)
        onChange?(batch)
    }
    func restorePersisted(_ value: PersistedAttachmentBatch) throws {
        try batch.restorePersisted(value)
        // Restore bytes and ready references only. Cold foreground restore may
        // re-upload on the NEXT explicit send, never on merely opening a chat.
        onChange?(batch)
    }
}
