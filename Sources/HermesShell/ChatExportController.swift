import SwiftUI

@MainActor
final class ChatExportController: ObservableObject {
    @Published var sharingFile: SharedTemporaryFile?
    @Published var readyFile: SharedTemporaryFile?
    @Published var progress: TranscriptPager.Progress?
    var task: Task<Void, Never>?
    @Published var failure: String?
    @Published var failedFullHistory = false
    var ticket = UUID()

    var isBusy: Bool { progress != nil }
    var hasReadyFile: Bool { readyFile != nil }

    func cancel() {
        ticket = UUID()
        task?.cancel()
        task = nil
        progress = nil
        readyFile = nil
        failure = nil
    }

    func shareReadyFile() {
        sharingFile = readyFile
        readyFile = nil
    }

    func dismissReadyFile() {
        readyFile = nil
    }

    func markFailure(_ message: String, fullHistory: Bool) {
        failure = message
        failedFullHistory = fullHistory
    }

    func dismissFailure() {
        failure = nil
    }
}
