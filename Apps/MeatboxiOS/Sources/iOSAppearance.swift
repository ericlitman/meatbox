import SwiftUI

extension Color {
    static let meatbox = Color(uiColor: UIColor { traits in
        if traits.userInterfaceStyle == .dark {
            return UIColor(red: 183 / 255, green: 165 / 255, blue: 1, alpha: 1)
        }
        return UIColor(red: 99 / 255, green: 75 / 255, blue: 198 / 255, alpha: 1)
    })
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
    static let detail = Color(uiColor: UIColor { traits in
        UIColor.label.resolvedColor(with: traits)
            .withAlphaComponent(traits.accessibilityContrast == .high ? 1 : 0.75)
    })
    static let well = Color(uiColor: .secondarySystemBackground)
    static let separator = Color(uiColor: .separator)
    static let problem = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ?
            UIColor(red: 1, green: 107 / 255, blue: 110 / 255, alpha: 1) :
            UIColor(red: 196 / 255, green: 30 / 255, blue: 36 / 255, alpha: 1)
    })
    static let hover = Color(uiColor: .tertiarySystemFill)
    static let selection = Color.meatbox.opacity(0.12)
    static let question = Font.title2.weight(.semibold)
    static let subject = Font.headline
    static let section = Font.subheadline.weight(.semibold)
    static let body = Font.body
    static let effect = Font.subheadline
    static let metadata = Font.footnote.weight(.medium)
    static let action = Font.body.weight(.semibold)
    static let leading: CGFloat = 3
}
