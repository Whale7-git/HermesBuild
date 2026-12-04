import Foundation

struct ParagraphMergeState: Equatable {
    private(set) var enabled: Bool

    init(finished: Bool) { enabled = finished }

    mutating func update(finished: Bool, selecting: Bool) {
        if !finished { enabled = false }
        else if !selecting { enabled = true }
    }
}
