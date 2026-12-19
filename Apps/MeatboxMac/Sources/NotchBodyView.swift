import AppKit
import MeatboxCore

final class NotchBodyView: NSView {
    let maskLayer = CAShapeLayer()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.mask = maskLayer
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func bodyContains(_ point: CGPoint) -> Bool {
        maskLayer.path?.contains(point) ?? false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bodyContains(local) else { return nil }
        for view in subviews.reversed() where !view.isHidden {
            guard let layer = view.layer, layer.opacity > 0 else { continue }
            let offset = layer.transform
            let adjusted = CGPoint(x: local.x - offset.m41, y: local.y - offset.m42)
            if let hit = view.hitTest(adjusted) {
                return hit
            }
        }
        return self
    }

    static func outline(
        in rect: CGRect, ear: CGFloat, bottomRadius: CGFloat, topRadius: CGFloat
    ) -> CGPath {
        NotchGeometry.outline(in: rect, ear: ear, bottomRadius: bottomRadius, topRadius: topRadius)
    }
}
