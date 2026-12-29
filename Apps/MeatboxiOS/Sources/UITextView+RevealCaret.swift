import UIKit

extension UITextView {
    @objc func revealCaret() {
        // UIKit posts text and keyboard changes before SwiftUI updates the layout.
        DispatchQueue.main.async { [self] in
            let ancestors = sequence(first: self as UIView, next: \.superview).dropFirst()
            let card = ancestors.lazy.compactMap { $0 as? UIScrollView }.first
            let caret = caretRect(for: selectedTextRange?.end ?? endOfDocument)
            for shown in bounds.height < caret.height * 4 ? [bounds, caret] : [caret] {
                let area = convert(shown, to: card).insetBy(dx: 0, dy: -12)
                card?.scrollRectToVisible(area, animated: false)
            }
        }
    }
}
