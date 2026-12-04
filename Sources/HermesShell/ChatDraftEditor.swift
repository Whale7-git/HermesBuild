import SwiftUI
import UIKit

struct ChatDraftMetrics: Equatable {
    var visibleLines: Int
    var isScrollable: Bool
}

struct ChatDraftEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let editable: Bool
    let returnSends: Bool
    let canSubmit: Bool
    let onSubmit: () -> Void
    let onComposition: (Bool) -> Void
    var onInputEvent: ((String) -> Void)? = nil
    var onMetricsChange: ((ChatDraftMetrics) -> Void)? = nil
    var onSelectionChange: ((Int) -> Void)? = nil
    var commandInsertion: ChatDraftCommandInsertion? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ChatDraftTextView {
        let view = ChatDraftTextView()
        view.delegate = context.coordinator
        view.onMetricsChange = { [weak coordinator = context.coordinator] metrics in
            coordinator?.parent.onMetricsChange?(metrics)
        }
        view.onWindow = { [weak coordinator = context.coordinator, weak view] in
            guard let view else { return }
            coordinator?.synchronizeFocus(view)
        }
        return view
    }

    func updateUIView(_ view: ChatDraftTextView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.applying = true
        defer { context.coordinator.applying = false }
        if view.isEditable != editable { view.isEditable = editable }
        let key: UIReturnKeyType = returnSends ? .send : .default
        if view.returnKeyType != key {
            view.returnKeyType = key
            if view.isFirstResponder { view.reloadInputViews() }
        }
        if view.markedTextRange == nil, view.text != text {
            let selection = view.selectedRange
            view.text = text
            let length = (text as NSString).length
            let location = min(selection.location, length)
            view.selectedRange = NSRange(location: location, length: min(selection.length, length - location))
            view.refresh()
        }
        context.coordinator.synchronizeFocus(view)
        context.coordinator.applyCommandInsertion(view, request: commandInsertion)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ChatDraftTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width >= 44 else { return nil }
        return CGSize(width: width, height: uiView.fittingHeight(width: width))
    }

    static func dismantleUIView(_ view: ChatDraftTextView, coordinator: Coordinator) {
        coordinator.active = false
        view.delegate = nil
        view.onWindow = nil
        view.resignFirstResponder()
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ChatDraftEditor
        var active = true
        var applying = false
        private var lastComposing = false
        private var selectionScheduled = false
        private var lastSelectionOffset: Int?
        private var focusScheduled = false
        private var returnScheduled = false
        private var appliedCommandToken: Int?
        init(_ parent: ChatDraftEditor) { self.parent = parent }

        func synchronizeFocus(_ view: ChatDraftTextView) {
            guard view.window != nil else { return }
            let wantsFocus = parent.focused && parent.editable
            guard view.isFirstResponder != wantsFocus, !focusScheduled else { return }
            focusScheduled = true
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self else { return }
                self.focusScheduled = false
                guard self.active, let view, view.window != nil else { return }
                if self.parent.focused && self.parent.editable {
                    if !view.isFirstResponder { view.becomeFirstResponder() }
                } else if view.isFirstResponder { view.resignFirstResponder() }
            }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            guard !applying else { return }
            let mode = textView.returnKeyType == .send ? "send" : "default"
            parent.onInputEvent?("开始输入 · returnKey=\(mode)")
            publish(textView)
            if !parent.focused { parent.focused = true }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            parent.onInputEvent?("结束输入")
            if applying {
                DispatchQueue.main.async { [weak self, weak textView] in
                    guard let self, self.active, let textView, !textView.isFirstResponder else { return }
                    self.publish(textView)
                    if self.parent.focused { self.parent.focused = false }
                }
                return
            }
            publish(textView)
            if parent.focused { parent.focused = false }
        }

        func textViewDidChange(_ textView: UITextView) {
            (textView as? ChatDraftTextView)?.refresh()
            publish(textView)
        }

        func textViewDidChangeSelection(_ textView: UITextView) { publish(textView) }

        func applyCommandInsertion(_ view: ChatDraftTextView,
                                   request: ChatDraftCommandInsertion?) {
            guard let request, appliedCommandToken != request.token else { return }
            appliedCommandToken = request.token
            guard view.markedTextRange == nil else {
                appliedCommandToken = nil
                return
            }
            view.text = request.text
            let end = (request.text as NSString).length
            view.selectedRange = NSRange(location: end, length: 0)
            view.refresh()
            publish(view)
            publishSelection(view)
        }

        private func publish(_ view: UITextView) {
            guard active, !applying else { return }
            let composing = view.markedTextRange != nil
            if composing != lastComposing {
                lastComposing = composing
                parent.onComposition(composing)
            }
            if !composing, parent.text != view.text { parent.text = view.text ?? "" }
            publishSelection(view)
        }

        private func publishSelection(_ view: UITextView) {
            guard active, !selectionScheduled else { return }
            selectionScheduled = true
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self else { return }
                self.selectionScheduled = false
                guard self.active, let view else { return }
                let offset = view.selectedRange.location
                guard self.lastSelectionOffset != offset else { return }
                self.lastSelectionOffset = offset
                self.parent.onSelectionChange?(offset)
            }
        }

        func returnRequested() {
            guard active, !returnScheduled else { return }
            returnScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.returnScheduled = false
                guard self.active, self.parent.editable, self.parent.canSubmit,
                      !self.lastComposing else { return }
                self.parent.onSubmit()
            }
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange,
                      replacementText text: String) -> Bool {
            shouldEdit(textView, replacement: text, origin: "单区间")
        }

        @available(iOS 26.0, *)
        func textView(_ textView: UITextView, shouldChangeTextInRanges ranges: [NSValue],
                      replacementText text: String) -> Bool {
            shouldEdit(textView, replacement: text, origin: "多区间")
        }

        private func shouldEdit(_ textView: UITextView, replacement: String, origin: String) -> Bool {
            guard let view = textView as? ChatDraftTextView else { return true }
            publish(view)
            let action = ChatInputPolicy.action(replacement: replacement,
                isReturnAction: !view.insertingDocumentText,
                composing: view.markedTextRange != nil || view.isWritingToolsActive,
                returnSends: parent.returnSends, canSubmit: parent.canSubmit)
            if let report = parent.onInputEvent, !replacement.isEmpty,
               replacement.unicodeScalars.count <= 4,
               replacement.unicodeScalars.allSatisfy({ [10, 13, 0x2028, 0x2029].contains($0.value) }) {
                let codes = replacement.unicodeScalars.map { String(format: "U+%04X", $0.value) }.joined(separator: " ")
                let result: String
                switch action {
                case .submit: result = "发送"
                case .consume: result = "忽略（当前不能发送）"
                case .edit: result = "插入换行"
                }
                report("\(origin) · \(codes) · \(result)")
            }
            switch action {
            case .submit: returnRequested(); return false
            case .consume: return false
            case .edit: return true
            }
        }

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange,
                      suggestedActions: [UIMenuElement]) -> UIMenu? {
            let newline = UIAction(title: "换行", image: UIImage(systemName: "return")) { [weak textView] _ in
                guard let view = textView as? ChatDraftTextView, view.isEditable,
                      view.markedTextRange == nil else { return }
                view.insertExplicitNewline()
            }
            return UIMenu(children: suggestedActions + [newline])
        }
    }
}

struct ChatDraftCommandInsertion: Equatable {
    var token: Int
    var text: String
}

final class ChatDraftTextView: UITextView {
    var onWindow: (() -> Void)?
    var onMetricsChange: ((ChatDraftMetrics) -> Void)?
    private(set) var insertingDocumentText = false
    private let placeholder = UILabel()
    private var previousWidth: CGFloat = 0
    private var measuredHeight: CGFloat = 0
    private var measuredWidth: CGFloat = 0
    private var measuredText = ""
    private var measuredFont: UIFont?
    private var measuredCategory: UIContentSizeCategory?
    private var measuredMetrics: ChatDraftMetrics?
    private var reportedMetrics: ChatDraftMetrics?

    init() {
        super.init(frame: .zero, textContainer: nil)
        backgroundColor = .clear
        font = .preferredFont(forTextStyle: .body)
        textColor = .label
        tintColor = UIColor(AppTheme.accent)
        adjustsFontForContentSizeCategory = true
        keyboardType = .default
        returnKeyType = .send
        enablesReturnKeyAutomatically = false // attachment-only sends remain possible
        isSecureTextEntry = false
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        showsVerticalScrollIndicator = false
        alwaysBounceVertical = false
        scrollsToTop = false
        contentInsetAdjustmentBehavior = .never
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        placeholder.text = "给 Hermes 发消息"
        placeholder.textColor = .placeholderText
        placeholder.font = font
        placeholder.adjustsFontForContentSizeCategory = true
        placeholder.isUserInteractionEnabled = false
        placeholder.isAccessibilityElement = false
        addSubview(placeholder)
        accessibilityLabel = "消息输入框"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindow?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        placeholder.font = font
        placeholder.frame = CGRect(x: 0, y: 0, width: bounds.width,
                                   height: ceil(font?.lineHeight ?? 22))
        placeholder.isHidden = !(text ?? "").isEmpty
        let pixelWidth = CGFloat(ChatDraftWidthPolicy.canonical(
            Double(bounds.width), scale: Double(traitCollection.displayScale)))
        if previousWidth != pixelWidth {
            previousWidth = pixelWidth
            invalidateIntrinsicContentSize()
        }
    }

    func fittingHeight(width: CGFloat) -> CGFloat {
        let line = ceil(font?.lineHeight ?? 22)
        let measuredWidth = CGFloat(ChatDraftWidthPolicy.canonical(
            Double(width), scale: Double(traitCollection.displayScale)))
        guard measuredWidth >= 44 else { return line }
        let value = text ?? ""
        let category = traitCollection.preferredContentSizeCategory
        if measuredHeight > 0, self.measuredWidth == measuredWidth, measuredText == value,
           measuredFont == font, measuredCategory == category,
           let cached = measuredMetrics {
            syncMetrics(cached, width: measuredWidth)
            return measuredHeight
        }
        let natural: CGFloat = value.isEmpty ? line :
            super.sizeThatFits(CGSize(width: measuredWidth, height: .greatestFiniteMagnitude)).height
        let lines = ChatDraftHeightPolicy.lines(
            naturalHeight: Double(natural), lineHeight: Double(line),
            accessibility: category.isAccessibilityCategory)
        let visible = CGFloat(ChatDraftHeightPolicy.height(
            lines: lines, lineHeight: Double(line)))
        let height = max(line, visible)
        let metrics = ChatDraftMetrics(visibleLines: lines,
                                       isScrollable: natural > visible + 0.5)
        measuredHeight = height
        self.measuredWidth = measuredWidth
        measuredText = value
        measuredFont = font
        measuredCategory = category
        measuredMetrics = metrics
        syncMetrics(metrics, width: measuredWidth)
        return height
    }

    private func syncMetrics(_ metrics: ChatDraftMetrics, width: CGFloat) {
        guard width > 20 else { return }
        guard reportedMetrics != metrics else { return }
        reportedMetrics = metrics
        DispatchQueue.main.async { [weak self] in
            guard let self, self.reportedMetrics == metrics else { return }
            self.onMetricsChange?(metrics)
        }
    }

    override var intrinsicContentSize: CGSize {
        let width = bounds.width
        let provisional = ceil(font?.lineHeight ?? 22)
        return CGSize(width: UIView.noIntrinsicMetric,
            height: width.isFinite && width >= 44
                ? fittingHeight(width: width) : provisional)
    }

    func refresh() {
        placeholder.isHidden = !(text ?? "").isEmpty
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    override func paste(_ sender: Any?) {
        insertingDocumentText = true
        defer { insertingDocumentText = false }
        super.paste(sender)
    }

    override var keyCommands: [UIKeyCommand]? {
        let modifiers: [UIKeyModifierFlags] = [.shift, .alternate]
        let commands = modifiers.map {
            UIKeyCommand(title: "换行", action: #selector(insertHardwareNewline),
                         input: "\r", modifierFlags: $0)
        }
        return (super.keyCommands ?? []) + commands
    }

    @objc private func insertHardwareNewline() {
        guard isEditable, markedTextRange == nil else { return }
        insertExplicitNewline()
    }

    func insertExplicitNewline() {
        guard let range = selectedTextRange else { return }
        let location = offset(from: beginningOfDocument, to: range.start)
        let previous = insertingDocumentText
        insertingDocumentText = true
        replace(range, withText: "\n")
        if let caret = position(from: beginningOfDocument, offset: location + 1) {
            selectedTextRange = textRange(from: caret, to: caret)
        }
        insertingDocumentText = previous
        refresh()
        delegate?.textViewDidChange?(self)
    }
}
