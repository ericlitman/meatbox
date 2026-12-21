import MeatboxCore
import SwiftUI

extension Color {
    static let meatbox = themed { $0.accent }

    static func themed(_ resolve: @escaping @Sendable (DesignTokens) -> Int) -> Color {
        Color(uiColor: UIColor { traits in
            let tokens = DesignTokens(traits.userInterfaceStyle == .dark ? .dark : .light,
                                      increasedContrast: traits.accessibilityContrast == .high)
            return UIColor(Color(sRGB: resolve(tokens)))
        })
    }
}

enum Appearance {
    static let inset: CGFloat = 16
    static let rowInset: CGFloat = 22
    static let inboxTile: CGFloat = 40
    static let historyPadding: CGFloat = 10
    static let wideInset: CGFloat = 16
    static let target: CGFloat = 44
    static let actionHeight: CGFloat = 48
    static let mark: CGFloat = 36
    static let radius: CGFloat = 10
    static let evidenceHeight: CGFloat = 240
    static let answerThumbnail: CGFloat = 60
    static let thumbnail: CGFloat = 56
    static let measure: CGFloat = 620
    static let detail = Color.themed { $0.detail }
    static let well = Color.themed { $0.card }
    static let separator = Color.themed { $0.separator }
    static let problem = Color.themed { $0.problem }
    static let hover = Color.themed { $0.hover }
    static let selection = Color.themed { $0.selection }
    static let question = Font.title2.weight(.semibold)
    static let subject = Font.headline
    static let section = Font.subheadline.weight(.semibold)
    static let body = Font.body
    static let effect = Font.subheadline
    static let metadata = Font.footnote.weight(.medium)
    static let action = Font.body.weight(.semibold)
    static let headings = [question, subject, section]
    static let leading: CGFloat = 3
}
