import SwiftUI

struct AttachmentImageFrame: Layout {
    let ratio: CGFloat?
    var tile = false
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let available = max(1, proposal.width ?? 320)
        if tile { return CGSize(width: available, height: available) }
        if InlineImageLayout.isLong(ratio: ratio) { return CGSize(width: available, height: InlineImageLayout.longHeight) }
        let value = InlineImageLayout.normalized(ratio) ?? (1 / InlineImageLayout.placeholderAspect)
        let width = min(available, InlineImageLayout.maxHeight / value)
        return CGSize(width: width, height: width * value)}
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) { for view in subviews { view.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) } }
}
