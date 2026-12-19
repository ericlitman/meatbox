import AppKit
import MeatboxCore

final class NotchBodyView: NSView {
    let maskLayer = CAShapeLayer()
    private(set) var outgoing = CALayer()
    let mark = NSButton()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.mask = maskLayer
        outgoing.backgroundColor = NSColor.black.cgColor
        outgoing.opacity = 0
        outgoing.zPosition = 1
        layer?.addSublayer(outgoing)
        mark.wantsLayer = true
        mark.isBordered = false
        mark.imagePosition = .imageOnly
        mark.imageScaling = .scaleNone
        mark.appearance = NSAppearance(named: .darkAqua)
        mark.focusRingType = .none
        mark.setButtonType(.momentaryChange)
        mark.toolTip = "Open Meatbox"
        addSubview(mark)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func installOutgoing(
        _ live: CGImage?, size: CGSize, state: NotchMotion.State, scale: CGFloat
    ) -> Bool {
        let prior = state.outgoing > 0 ? outgoing : nil
        let priorSize = prior?.bounds.size ?? .zero
        let liveSize = live == nil ? .zero : size
        let canvas = CGSize(width: max(liveSize.width, priorSize.width),
                            height: max(liveSize.height, priorSize.height))
        guard canvas.width > 0, canvas.height > 0 else { return false }
        let next = CALayer()
        next.backgroundColor = NSColor.black.cgColor
        next.opacity = 1
        next.zPosition = 1
        next.bounds = CGRect(origin: .zero, size: canvas)
        if let live, state.content > 0 {
            let image = CALayer()
            image.contents = live
            image.contentsScale = scale
            image.contentsGravity = .top
            image.opacity = Float(state.content)
            image.bounds = CGRect(origin: .zero, size: size)
            image.position = CGPoint(x: canvas.width / 2, y: canvas.height - size.height / 2)
            next.addSublayer(image)
        }
        if let prior {
            prior.removeFromSuperlayer()
            prior.zPosition = 0
            prior.opacity = Float(state.outgoing)
            prior.position = CGPoint(x: canvas.width / 2, y: canvas.height - priorSize.height / 2)
            next.addSublayer(prior)
        } else {
            outgoing.removeFromSuperlayer()
        }
        outgoing = next
        layer?.addSublayer(next)
        return true
    }

    func sizeOutgoing(to minimum: CGSize) {
        let size = CGSize(width: max(outgoing.bounds.width, minimum.width),
                          height: max(outgoing.bounds.height, minimum.height))
        outgoing.bounds = CGRect(origin: .zero, size: size)
        for child in outgoing.sublayers ?? [] {
            child.position = CGPoint(x: size.width / 2, y: size.height - child.bounds.height / 2)
        }
    }

    func clearOutgoing() {
        outgoing.opacity = 0
        outgoing.sublayers = nil
        outgoing.bounds = .zero
    }

    func bodyContains(_ point: CGPoint) -> Bool {
        maskLayer.path?.contains(point) ?? false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bodyContains(local) else { return nil }
        let covered = outgoing.opacity > 0
        for view in subviews.reversed() where !view.isHidden && (!covered || view === mark) {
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
