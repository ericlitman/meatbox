import AppKit
import SwiftUI

final class NotchBodyView: NSView {
    let maskLayer = CAShapeLayer()
    var hover: ((Bool) -> Void)?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.mask = maskLayer
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect,
                                                              .mouseEnteredAndExited],
                                       owner: self, userInfo: nil))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func mouseEntered(with _: NSEvent) {
        hover?(true)
    }

    override func mouseExited(with _: NSEvent) {
        hover?(false)
    }

    func bodyContains(_ point: CGPoint) -> Bool {
        maskLayer.path?.contains(point) ?? false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard bodyContains(convert(point, from: superview)) else { return nil }
        return super.hitTest(point)
    }

    static func outline(
        in rect: CGRect, ear: CGFloat, bottomRadius: CGFloat, topRadius: CGFloat
    ) -> CGPath {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: bottomRadius, bottomLeadingRadius: topRadius,
            bottomTrailingRadius: topRadius, topTrailingRadius: bottomRadius, style: .continuous
        )
        let base = shape.path(in: rect.insetBy(dx: ear, dy: 0)).cgPath
        guard ear > 0 else { return base }
        let ears = CGMutablePath()
        for edge in [rect.minX, rect.maxX] {
            let side = edge == rect.minX ? ear : -ear
            ears.move(to: CGPoint(x: edge, y: rect.maxY))
            ears.addQuadCurve(to: CGPoint(x: edge + side, y: rect.maxY - ear),
                              control: CGPoint(x: edge + side, y: rect.maxY))
            ears.addLine(to: CGPoint(x: edge + side, y: rect.maxY))
            ears.closeSubpath()
        }
        return base.union(ears)
    }
}
