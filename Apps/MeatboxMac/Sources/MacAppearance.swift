import MeatboxCore
import SwiftUI

extension Color {
    static let meatbox = themed { $0.accent }

    static func themed(_ resolve: @escaping @Sendable (DesignTokens) -> Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [
                .aqua, .darkAqua, .accessibilityHighContrastAqua,
                .accessibilityHighContrastDarkAqua,
            ])
            let dark = match == .darkAqua || match == .accessibilityHighContrastDarkAqua
            let increased = match == .accessibilityHighContrastAqua
                || match == .accessibilityHighContrastDarkAqua
            let value = resolve(DesignTokens(dark ? .dark : .light, increasedContrast: increased))
            return NSColor(Color(sRGB: value))
        })
    }
}

enum Appearance {
    static let inset = DesignTokens.readerInset
    static let rowInset: CGFloat = 22
    static let inboxTile: CGFloat = 36
    static let historyPadding: CGFloat = 8
    static let target: CGFloat = 28
    static let actionHeight: CGFloat = 36
    static let mark: CGFloat = 32
    static let radius: CGFloat = 9
    static let evidenceHeight: CGFloat = 340
    static let answerThumbnail: CGFloat = 68
    static let thumbnail: CGFloat = 48
    static let measure = ("0" as NSString)
        .size(withAttributes: [.font: NSFont.systemFont(ofSize: 14)]).width * 66
    static let detail = Color.themed { $0.detail }
    static let well = Color.themed { $0.card }
    static let problem = Color.themed { $0.problem }
    static let selection = Color.themed { $0.selection }
    static let question = Font.system(size: DesignTokens.question, weight: .semibold)
    static let inbox = Font.system(size: 17, weight: .semibold)
    static let subject = Font.system(size: 15, weight: .semibold)
    static let section = Font.system(size: 13, weight: .semibold)
    static let body = Font.system(size: DesignTokens.body)
    static let effect = Font.system(size: 13.5)
    static let metadata = Font.system(size: DesignTokens.metadata, weight: .medium)
    static let action = Font.system(size: DesignTokens.body, weight: .semibold)
    static let headings = [subject, action, section]
    static let leading: CGFloat = 3.5

    static func comparisonHeight(_ available: CGFloat) -> CGFloat {
        ComparisonLayout.wellHeight(available: available - actionHeight - target * 2, phone: false)
    }
}

struct ReaderMargins: ViewModifier {
    @Environment(\.palette) private var palette
    @State private var scrolls = false

    private var trailing: CGFloat {
        guard scrolls, !palette.coloredStatus, NSScroller.preferredScrollerStyle == .legacy else {
            return Appearance.inset
        }
        let width = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        return max(0, Appearance.inset - width)
    }

    func body(content: Content) -> some View {
        content
            .contentMargins(.leading, Appearance.inset, for: .scrollContent)
            .contentMargins(.trailing, trailing, for: .scrollContent)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height > geometry.containerSize.height
            } action: { _, value in scrolls = value }
    }
}

struct SecondaryAction: ButtonStyle {
    var tinted = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(Appearance.action)
            .padding(.horizontal, 14).frame(minHeight: Appearance.actionHeight)
            .foregroundStyle(tinted ? Color.meatbox : .primary)
            .background {
                let shape = RoundedRectangle(cornerRadius: 10)
                if tinted {
                    shape.fill(Appearance.selection)
                } else {
                    shape.fill(.quaternary)
                }
            }
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}
