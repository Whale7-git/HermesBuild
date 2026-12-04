import Foundation

struct ChatComposerInsertion: Equatable {
    var token = 0
    var text = ""
    var quote: ChatQuote.Reference? = nil
}

enum ChatComposerInsertionPlan {
    static func append(_ insertion: String, to draft: String) -> String {
        guard !insertion.isEmpty else { return draft }
        let separator: String
        if draft.isEmpty || draft.hasSuffix("\n\n") {
            separator = ""
        } else if draft.hasSuffix("\n") {
            separator = "\n"
        } else {
            separator = "\n\n"
        }
        return draft + separator + insertion
    }
}
