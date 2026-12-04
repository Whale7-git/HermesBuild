import SwiftUI
import UIKit

struct MessageSelectionText: Identifiable {
    let id = UUID()
    let text: String
}

struct MessageTextSelectionSheet: View {
    let text: String
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            SelectableMessageTextView(text: text)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("选择文字")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(copied ? "已复制" : "复制全文") {
                            UIPasteboard.general.string = text
                            copied = true
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("完成") { dismiss() }
                    }
                }
        }
        .presentationDragIndicator(.visible)
    }
}

private struct SelectableMessageTextView: UIViewControllerRepresentable {
    let text: String

    func makeUIViewController(context: Context) -> MessageSelectionController {
        MessageSelectionController(text: text)
    }

    func updateUIViewController(_ controller: MessageSelectionController, context: Context) {
    }
}

private final class MessageSelectionController: UIViewController {
    private let source: String
    private let textView = UITextView()
    private var didStartSelection = false

    init(text: String) {
        source = text
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = true
        textView.backgroundColor = .systemBackground
        textView.textColor = .label
        textView.font = .preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.textContainerInset = UIEdgeInsets(top: 16, left: 16, bottom: 24, right: 16)
        textView.accessibilityLabel = "回复原文，可选择文字"
        textView.text = source
        view = textView
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didStartSelection, !source.isEmpty else { return }
        didStartSelection = true
        textView.selectedRange = NSRange(location: 0, length: 0)
        if textView.becomeFirstResponder() { textView.select(nil) }
    }
}
