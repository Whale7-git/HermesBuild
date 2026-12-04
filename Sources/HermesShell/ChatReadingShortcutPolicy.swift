import Foundation

enum ChatReadingShortcutPolicy {
    static let minimumUTF16Length = 1000

    static func showInline(text: String, isStreaming: Bool,
                           showsCopy: Bool) -> Bool {
        !isStreaming && showsCopy && text.utf16.count >= minimumUTF16Length
    }
}
