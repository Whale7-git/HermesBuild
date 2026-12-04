import SwiftUI
import UIKit

struct HermesAvatar: View {
    var size: CGFloat = 20
    var tint: Color = AppTheme.accent

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(tint.opacity(0.16))
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .stroke(tint.opacity(0.45), lineWidth: max(0.6, size * 0.04))
            head
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var head: some View {
        let eyeW = size * 0.14
        let eyeH = size * 0.18
        let gap = size * 0.12
        let mouthW = size * 0.30
        return VStack(spacing: size * 0.10) {
            HStack(spacing: gap) {
                RoundedRectangle(cornerRadius: eyeW * 0.35)
                    .fill(tint).frame(width: eyeW, height: eyeH)
                RoundedRectangle(cornerRadius: eyeW * 0.35)
                    .fill(tint).frame(width: eyeW, height: eyeH)
            }
            RoundedRectangle(cornerRadius: mouthW * 0.5)
                .fill(tint.opacity(0.85))
                .frame(width: mouthW, height: max(0.8, size * 0.055))
        }
    }
}

struct HermesLogo: View {
    var size: CGFloat = 32
    var body: some View {
        if let image = Self.bundledIcon {
            Image(uiImage: image)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
                .accessibilityHidden(true)
        } else {
            HermesAvatar(size: size)
        }
    }

    private static let bundledIcon: UIImage? = {
        for name in ["AppIcon60x60@3x", "AppIcon60x60@2x", "AppIcon60x60"] {
            if let path = Bundle.main.path(forResource: name, ofType: "png"),
               let image = UIImage(contentsOfFile: path) { return image }
        }
        return nil
    }()
}

struct ChromeIcon: View {
    let symbol: String
    var body: some View {
        Image(systemName: symbol)
            .font(.body.weight(.medium))
            .foregroundStyle(.primary)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}

struct HermesPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(enabled ? AppTheme.onAction : Color.secondary)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(enabled ? AppTheme.action : AppTheme.softFill,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

struct SessionRowContainer<Content: View>: View {
    private let showsSeparator: Bool
    private let content: Content

    init(showsSeparator: Bool = true, @ViewBuilder content: () -> Content) {
        self.showsSeparator = showsSeparator
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            content
            if showsSeparator {
                Rectangle()
                    .fill(AppTheme.hairline)
                    .frame(height: 0.5)
                    .padding(.leading, 74)
                    .padding(.trailing, 12)
            }
        }
    }
}

struct SessionRowContent: View {
    let title: String
    var preview: String? = nil
    var context: String? = nil
    var date: Date? = nil
    var pinned = false
    var running = false
    var task: SessionTaskSummary? = nil
    var selected = false
    var completed = false
    var badge: String? = nil
    var highlight: String? = nil
    var symbol: String? = nil
    var symbolTint: Color? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol ?? (pinned ? "pin.fill" : "bubble.left.and.bubble.right"))
                .font(.caption.weight(.medium))
                .foregroundStyle(symbolTint ?? (selected ? AppTheme.accent : Color.secondary))
                .frame(width: 28, height: 32)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .center, spacing: 6) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if running || task != nil {
                        Circle()
                            .fill(task?.needsAttention == true ? AppTheme.warning : AppTheme.success)
                            .frame(width: 6, height: 6)
                            .accessibilityLabel(task?.title ?? "正在运行")
                    }
                    Spacer(minLength: 6)
                    if completed {
                        Circle().fill(AppTheme.accent).frame(width: 6, height: 6)
                            .accessibilityLabel("有新回复")
                    }
                    if let date {
                        Text(ChatPresentation.shortAge(date))
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    if let badge, !badge.isEmpty {
                        Text(badge)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(AppTheme.softFill, in: Capsule())
                            .fixedSize()
                    }
                }
                if let task {
                    Text(task.detail)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(task.needsAttention ? AppTheme.warning : Color.secondary)
                        .lineLimit(1)
                } else if let preview, !preview.isEmpty {
                    Text(previewText(preview))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let context, !context.isEmpty {
                    Text(context).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(minHeight: 48, alignment: .topLeading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
        .background(selected ? AppTheme.userFill : Color.clear,
                    in: RoundedRectangle(cornerRadius: AppTheme.radiusL, style: .continuous))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue([pinned ? "已置顶" : "", task?.title ?? ""]
            .filter { !$0.isEmpty }.joined(separator: "，"))
    }

    private func previewText(_ raw: String) -> AttributedString {
        var text = AttributedString(raw)
        guard let needle = highlight?.trimmingCharacters(in: .whitespacesAndNewlines),
              !needle.isEmpty,
              let range = text.range(of: needle, options: [.caseInsensitive]) else { return text }
        text[range].backgroundColor = AppTheme.accent.opacity(0.18)
        return text
    }
}
