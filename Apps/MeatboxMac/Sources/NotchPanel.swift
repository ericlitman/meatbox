import AppKit
import MeatboxCore
import SwiftUI

final class NotchPanel: NSPanel {
    let body = NotchBody()
    let mark = NSButton()
    private let decoration = NSWindow(contentRect: .zero, styleMask: .borderless,
                                      backing: .buffered, defer: true)
    private let shadow = CALayer()
    private let bridge = CALayer()
    var animation: Task<Void, Never>?
    private var velocity = CGSize.zero
    var visiting = false
    override var canBecomeKey: Bool {
        visiting
    }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        level = .statusBar
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isRestorable = false
        isMovable = false
        animationBehavior = .none
        contentView = body
        mark.isBordered = false
        mark.imagePosition = .noImage
        mark.appearance = NSAppearance(named: .darkAqua)
        mark.focusRingType = .none
        mark.setButtonType(.momentaryChange)
        mark.toolTip = "Open Meatbox"
        body.addSubview(mark)
        decoration.ignoresMouseEvents = true
        decoration.collectionBehavior = collectionBehavior
        decoration.level = level
        decoration.contentView?.wantsLayer = true
        decoration.contentView?.layer?.addSublayer(shadow)
        decoration.contentView?.layer?.addSublayer(bridge)
        shadow.shadowColor = NSColor.black.cgColor
        shadow.shadowOffset = CGSize(width: 0, height: -6)
        shadow.shadowRadius = 18
        bridge.backgroundColor = NSColor.black.cgColor
        for window in [self, decoration] {
            window.hasShadow = false
            window.isOpaque = false
            window.backgroundColor = .clear
        }
    }

    func relinquishKey() {
        guard isKeyWindow else { return }
        orderOut(nil)
        orderFrontRegardless()
    }

    func fadeOut(_ host: NSView) {
        guard !host.isHidden, let layer = host.layer else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.1 : 0.08
        layer.add(fade, forKey: "dismiss")
    }

    func update(_ count: ActionableCountDisplay) {
        let label: String
        let symbol: NSImage?
        switch count {
        case let .stale(value):
            symbol = NSImage(systemSymbolName: "clock", accessibilityDescription: nil)
            label = "\(value)"
        case .live(0):
            symbol = nil
            label = "–"
        default:
            symbol = NSImage(size: CGSize(width: 6, height: 6), flipped: false) { rect in
                NSColor(srgbRed: 183 / 255, green: 165 / 255, blue: 1, alpha: 1).setFill()
                NSBezierPath(ovalIn: rect).fill()
                return true
            }
            label = count.badge
        }
        let title = NSMutableAttributedString()
        if let symbol {
            let attachment = NSTextAttachment()
            attachment.image = symbol
            attachment.bounds = CGRect(x: 0, y: 5 - symbol.size.height / 2,
                                       width: symbol.size.width, height: symbol.size.height)
            title.append(NSAttributedString(attachment: attachment))
            title.append(NSAttributedString(string: " ", attributes: [.kern: 3]))
        }
        title.append(NSAttributedString(string: label, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: count == .live(0) ? NSColor.lightGray : NSColor.white,
        ]))
        mark.attributedTitle = title
        mark.setAccessibilityLabel(count.description)
    }

    private func draw(_ frame: CGRect, layout: NotchGeometry, mode: NotchGeometry.Body) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        setFrame(frame, display: false)
        mark.frame = body.bounds
        let path = body.outline(mode, flat: layout.neck == nil)
        body.maskLayer.frame = body.bounds
        body.maskLayer.path = path
        let open = mode != .collapsed
        guard open || layout.bridge != nil else {
            hideDecoration()
            return
        }
        let bounds = frame.insetBy(dx: -36, dy: -18).offsetBy(dx: 0, dy: -18)
            .union(layout.bridge ?? .null)
        decoration.setFrame(bounds, display: false)
        shadow.frame = frame.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
        shadow.shadowPath = path
        shadow.shadowOpacity = open ? 0.22 : 0
        bridge.frame = layout.bridge?.offsetBy(dx: -bounds.minX, dy: -bounds.minY) ?? .zero
        if decoration.parent == nil {
            addChildWindow(decoration, ordered: .below)
        }
    }

    func hideDecoration() {
        if decoration.parent != nil {
            removeChildWindow(decoration)
            decoration.orderOut(nil)
        }
    }
}

final class NotchBody: NSView {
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

    func outline(_ mode: NotchGeometry.Body, flat: Bool) -> CGPath {
        let collapsed = mode == .collapsed
        let radius = flat && collapsed ? 12 : mode.radius
        let top: CGFloat = flat ? (collapsed ? 12 : 14) : 0
        let ear = flat ? 0 : min(collapsed ? 6 : 10, bounds.width / 2, bounds.height / 2)
        let shape = UnevenRoundedRectangle(topLeadingRadius: radius, bottomLeadingRadius: top,
                                           bottomTrailingRadius: top, topTrailingRadius: radius,
                                           style: .continuous)
        let base = shape.path(in: bounds.insetBy(dx: ear, dy: 0)).cgPath
        guard ear > 0 else { return base }
        let ears = CGMutablePath()
        for edge in [bounds.minX, bounds.maxX] {
            let side = edge == 0 ? ear : -ear
            ears.move(to: CGPoint(x: edge, y: bounds.maxY))
            ears.addQuadCurve(to: CGPoint(x: edge + side, y: bounds.maxY - ear),
                              control: CGPoint(x: edge + side, y: bounds.maxY))
            ears.addLine(to: CGPoint(x: edge + side, y: bounds.maxY))
            ears.closeSubpath()
        }
        return base.union(ears)
    }
}

extension NotchPanel {
    func animate(
        to frame: CGRect, geometry: NotchGeometry, host: NSView?,
        from prior: NotchGeometry.Body, mode: NotchGeometry.Body
    ) {
        animation?.cancel()
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let start = self.frame.size
        let delta = CGSize(width: frame.width - start.width, height: frame.height - start.height)
        let initial = velocity
        let spring = mode.spring(from: prior)
        let instant = reduce || !isVisible || prior == mode
        let duration = instant ? 0 : spring.settlingDuration(target: delta.animatableData,
                                                             epsilon: 0.001)
        let collapsed = mode == .collapsed
        if instant {
            draw(frame, layout: geometry, mode: mode)
            align(host, target: frame)
        }
        let fade = reduce ? 0.1 : (collapsed ? 0.08 : 0.12)
        if let host {
            host.alphaValue = collapsed ? 1 : 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = fade
                host.animator().alphaValue = collapsed ? 0 : 1
            }
        }
        animation = Task { [self] in
            let began = CACurrentMediaTime()
            while !Task.isCancelled {
                let elapsed = CACurrentMediaTime() - began
                guard elapsed < duration else { break }
                let value = spring.value(target: delta.animatableData,
                                         initialVelocity: initial.animatableData, time: elapsed)
                velocity.animatableData = spring.velocity(target: delta.animatableData,
                                                          initialVelocity: initial.animatableData,
                                                          time: elapsed)
                var size = start
                size.animatableData += value
                draw(geometry.frame(size: size), layout: geometry, mode: mode)
                align(host, target: frame)
                try? await Task.sleep(for: .milliseconds(8))
            }
            guard !Task.isCancelled else { return }
            velocity = .zero
            draw(frame, layout: geometry, mode: mode)
            align(host, target: frame)
            if let host {
                host.isHidden = collapsed
            }
        }
    }

    private func align(_ host: NSView?, target: CGRect) {
        guard let host else { return }
        let originX = host.frame.width == target.width ? target.minX - frame.minX :
            (frame.width - host.frame.width) / 2
        host.setFrameOrigin(CGPoint(x: originX, y: frame.height - host.frame.height))
    }
}

private extension NotchGeometry.Body {
    func spring(from prior: Self) -> Spring {
        if self == .collapsed {
            return Spring(response: 0.25, dampingRatio: 1)
        }
        if self == .peek {
            return Spring(response: 0.28, dampingRatio: 0.90)
        }
        if prior == .collapsed || prior == .peek {
            return Spring(response: 0.38, dampingRatio: 0.86)
        }
        return Spring(response: 0.32, dampingRatio: 0.92)
    }
}
