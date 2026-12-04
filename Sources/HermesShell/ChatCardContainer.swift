import SwiftUI

struct ChatCardContainer<Content: View>: View {
    let size: CGSize
    let topInset: CGFloat
    let bottomInset: CGFloat
    let progress: CGFloat
    let translation: CGFloat
    let reduceMotion: Bool
    let showsDismissSurface: Bool
    var suppressVerticalScroll: Bool = false
    let onDismiss: () -> Void
    let content: Content

    init(size: CGSize, topInset: CGFloat, bottomInset: CGFloat,
         progress: CGFloat, translation: CGFloat, reduceMotion: Bool,
         showsDismissSurface: Bool, suppressVerticalScroll: Bool = false,
         onDismiss: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.size = size
        self.topInset = topInset
        self.bottomInset = bottomInset
        self.progress = progress
        self.translation = translation
        self.reduceMotion = reduceMotion
        self.showsDismissSurface = showsDismissSurface
        self.suppressVerticalScroll = suppressVerticalScroll
        self.onDismiss = onDismiss
        self.content = content()
    }

    private var style: ChatCardPresentation.Style {
        ChatCardPresentation.style(progress: Double(progress),
                                   reduceMotion: reduceMotion)
    }

    var body: some View {
        content
            .scrollDisabled(suppressVerticalScroll)
            .frame(width: size.width, height: size.height)
            .padding(.top, topInset)
            .padding(.bottom, bottomInset)
            .frame(width: size.width, height: size.height + topInset + bottomInset)
            .background(AppTheme.canvas)
            .overlay {
                if showsDismissSurface {
                    Color.black.opacity(style.cardDim)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: onDismiss)
                        .accessibilityLabel("关闭会话侧栏")
                        .accessibilityAddTraits(.isButton)
                }
            }
            .clipShape(RoundedRectangle(
                cornerRadius: CGFloat(style.cornerRadius), style: .continuous))
            .shadow(color: .black.opacity(style.shadowOpacity),
                    radius: style.shadowRadius, x: -3, y: 0)
            .offset(x: translation)
    }
}
