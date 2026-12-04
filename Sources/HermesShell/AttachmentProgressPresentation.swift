import Foundation

enum AttachmentProgressPresentation {

    static func text(for progress: AttachmentTransferProgress?) -> String? {
        guard let progress else { return nil }
        if let fraction = progress.fraction {
            let percent = Int((fraction * 100).rounded(.down))
            return "上传 \(percent)%"
        }
        return "已上传 " + bytes(progress.receivedBytes)
    }

    static func hasDeterminateProgress(_ progress: AttachmentTransferProgress?) -> Bool {
        progress?.fraction != nil
    }

    static func downloadText(receivedBytes: Int, expectedBytes: Int?) -> String {
        let received = max(0, receivedBytes)
        guard let expected = expectedBytes, expected > 0 else {
            return "正在下载 · 已接收 " + bytes(received)
        }
        let ratio = (Double(received) / Double(expected) * 100).rounded(.down)
        let percentage = Int(min(100.0, max(0.0, ratio)))
        return "正在下载 \(percentage)% · " + bytes(received) + " / " + bytes(expected)
    }

    static func shouldUpdate(previous: AttachmentTransferProgress?,
                             next: AttachmentTransferProgress) -> Bool {
        guard let previous else { return true }
        if previous.fraction == nil || next.fraction == nil {
            return previous.receivedBytes != next.receivedBytes
        }
        return percent(previous) != percent(next)
    }

    private static func percent(_ progress: AttachmentTransferProgress) -> Int {
        guard let fraction = progress.fraction else { return -1 }
        return Int((fraction * 100).rounded(.down))
    }

    static func bytes(_ count: Int) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.isAdaptive = true
        return formatter.string(fromByteCount: Int64(count))
    }
}
