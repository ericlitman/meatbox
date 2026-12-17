import MeatboxCore
import SwiftUI

extension Color {
    static let meatbox = Color(nsColor: NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor(srgbRed: 183 / 255, green: 165 / 255, blue: 1, alpha: 1)
        }
        return NSColor(srgbRed: 99 / 255, green: 75 / 255, blue: 198 / 255, alpha: 1)
    })
}

enum Appearance {
    static let inset: CGFloat = 20
    static let rowInset: CGFloat = 22
    static let inboxTile: CGFloat = 36
    static let historyPadding: CGFloat = 8
    static let wideInset: CGFloat = 24
    static let target: CGFloat = 28
    static let actionHeight: CGFloat = 36
    static let mark: CGFloat = 32
    static let radius: CGFloat = 9
    static let evidenceHeight: CGFloat = 340
    static let answerThumbnail: CGFloat = 68
    static let thumbnail: CGFloat = 48
    static let measure = ("0" as NSString)
        .size(withAttributes: [.font: NSFont.systemFont(ofSize: 14)]).width * 66
    static let detail = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ?
            NSColor(white: 0.75, alpha: 1) : NSColor(white: 0.25, alpha: 1)
    })
    static let well = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ?
            NSColor(white: 0.145, alpha: 1) : NSColor(white: 0.955, alpha: 1)
    })
    static let separator = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ?
            NSColor(white: 1, alpha: 0.12) : NSColor(white: 0, alpha: 0.12)
    })
    static let problem = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ?
            NSColor(srgbRed: 1, green: 107 / 255, blue: 110 / 255, alpha: 1) :
            NSColor(srgbRed: 196 / 255, green: 30 / 255, blue: 36 / 255, alpha: 1)
    })
    static let hover = Color.primary.opacity(0.06)
    static let selection = Color.meatbox.opacity(0.14)
    static let question = Font.system(size: 22, weight: .semibold)
    static let inbox = Font.system(size: 17, weight: .semibold)
    static let subject = Font.system(size: 15, weight: .semibold)
    static let section = Font.system(size: 13, weight: .semibold)
    static let body = Font.system(size: 14)
    static let effect = Font.system(size: 13.5)
    static let metadata = Font.system(size: 12, weight: .medium)
    static let action = Font.system(size: 14, weight: .semibold)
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

extension ReaderPalette {
    static let attached = ReaderPalette(
        text: Color(sRGB: 0xF7F7FA), coloredStatus: true, detail: Color(sRGB: 0xBCBCC5),
        metadata: Color(sRGB: 0xA3A3AF), well: Color(sRGB: 0x101012),
        separator: Color(sRGB: 0x29292F), hover: Color(sRGB: 0x151518),
        selection: Color(sRGB: 0x211C35), received: Color(sRGB: 0x73D9AC),
        attention: Color(sRGB: 0xFFD17C), problem: Color(sRGB: 0xFF938F)
    )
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
