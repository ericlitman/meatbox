import AppKit
import MeatboxCore

final class NotchPanel: NSPanel {
    let body = NotchBodyView()
    let mark = NSButton()
    private let decoration = NSWindow(contentRect: .zero, styleMask: .borderless,
                                      backing: .buffered, defer: true)
    private let shadow = CALayer()
    private let bridge = CALayer()
    private weak var host: NSView?
    private var current = NotchMotion.State(rect: .zero, shape: .init(.collapsed, flat: true))
    var motion: NotchMotion?
    var driver: CADisplayLink?
    var visiting = false
    override var canBecomeKey: Bool {
        visiting
    }

    var bodyScreenRect: CGRect {
        convertToScreen(body.convert(body.bounds, to: nil))
    }

    func bodyContains(_ point: CGPoint) -> Bool {
        body.bodyContains(body.convert(point, from: nil))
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
        contentView?.wantsLayer = true
        contentView?.addSubview(body)
        mark.isBordered = false
        mark.imagePosition = .imageOnly
        mark.imageScaling = .scaleNone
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

    override func orderOut(_ sender: Any?) {
        stopLink()
        hideDecoration()
        super.orderOut(sender)
    }

    func relinquishKey() {
        guard isKeyWindow else { return }
        orderOut(nil)
        orderFrontRegardless()
    }

    func fadeOut(_ host: NSView, closing: Bool) {
        guard !host.isHidden, let layer = host.layer else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = NotchMotion.fadeDuration(
            closing: closing, reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
        layer.add(fade, forKey: "content")
    }

    func animate(to layout: NotchLayout, host: NSView?, from prior: NotchGeometry.Body) {
        let rect = layout.frame
        let geometry = layout.geometry
        let mode = layout.mode
        stopLink()
        self.host = host
        let showing = !isVisible
        let shape = NotchShapeState(mode, flat: geometry.neck == nil)
        let anchored = current.rect == geometry.frame(size: current.rect.size)
        if showing {
            current = NotchMotion.State(rect: rect, shape: shape,
                                        opacity: 0, content: mode == .collapsed ? 0 : 1)
        } else if !anchored || current.shape.flat != shape.flat {
            current.rect = geometry.frame(size: current.rect.size)
            current.shape = shape
            current.velocity = .zero
            current.progressVelocity = 0
        }
        let transition = NotchMotion(
            from: current, to: layout, prior: prior,
            reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
        motion = transition
        let bounds = geometry.envelope(from: transition.bounds, to: rect)
        withoutActions {
            if showing, mode == .collapsed {
                host?.isHidden = true
            } else if mode != .collapsed {
                host?.setFrameSize(rect.size)
                host?.isHidden = false
            }
            mark.isHidden = false
            setFrame(bounds.panel, display: false)
            decoration.setFrame(bounds.decoration, display: false)
            render(transition.start, geometry: geometry)
            if showing {
                orderFrontRegardless()
            }
            if decoration.parent == nil {
                addChildWindow(decoration, ordered: .below)
            }
        }
        startLink()
    }

    func draw(_ state: NotchMotion.State, geometry: NotchGeometry) {
        withoutActions {
            render(state, geometry: geometry)
        }
    }

    func settle(_ transition: NotchMotion) {
        let target = transition.target
        let bounds = transition.geometry.envelope(from: target.rect, to: target.rect)
        withoutActions {
            if frame != bounds.panel {
                setFrame(bounds.panel, display: false)
            }
            if decoration.frame != bounds.decoration {
                decoration.setFrame(bounds.decoration, display: false)
            }
            render(target, geometry: transition.geometry)
            host?.isHidden = target.content == 0
            mark.isHidden = target.content == 1
            if target.content == 0, transition.geometry.bridge == nil {
                hideDecoration()
            }
        }
    }

    private func render(_ state: NotchMotion.State, geometry: NotchGeometry) {
        current = state
        let rect = state.rect
        body.frame = convertFromScreen(rect)
        body.alphaValue = state.opacity
        let shape = state.shape
        let path = NotchBodyView.outline(in: body.bounds, ear: shape.ear,
                                         bottomRadius: shape.bottomRadius,
                                         topRadius: shape.topRadius)
        body.maskLayer.frame = body.bounds
        body.maskLayer.path = path
        shadow.frame = decoration.convertFromScreen(rect)
        shadow.shadowPath = path
        shadow.shadowOpacity = Float(shape.shadowOpacity * state.opacity)
        bridge.frame = geometry.bridge.map { decoration.convertFromScreen($0) } ?? .zero
        bridge.opacity = Float(state.opacity)
        mark.frame = body.bounds
        mark.alphaValue = 1 - state.content
        if let host, !host.isHidden {
            host.alphaValue = state.content
            host.setFrameOrigin(CGPoint(x: (body.bounds.width - host.frame.width) / 2,
                                        y: body.bounds.height - host.frame.height + state.slide))
        }
    }

    private func withoutActions(_ changes: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        changes()
        CATransaction.commit()
    }

    private func hideDecoration() {
        if decoration.parent != nil {
            removeChildWindow(decoration)
            decoration.orderOut(nil)
        }
    }
}

extension NotchPanel {
    func update(_ count: ActionableCountDisplay) {
        mark.setAccessibilityLabel(count.description)
        let icon: NSImage?
        let label: String
        switch count {
        case let .live(value):
            icon = Self.live
            label = "\(value)"
        case let .stale(value):
            icon = Self.stale
            label = "\(value)"
        case .unknownUnavailable:
            mark.image = Self.unavailable
            mark.attributedTitle = NSAttributedString()
            return
        }
        guard let icon else {
            mark.image = nil
            return
        }
        let text = NSAttributedString(string: label, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white,
        ])
        let offset = icon.size.width + 4
        let size = CGSize(width: ceil(offset + text.size().width), height: 16)
        mark.image = NSImage(size: size, flipped: false) { rect in
            icon.draw(at: CGPoint(x: 0, y: rect.midY - icon.size.height / 2),
                      from: .zero, operation: .sourceOver, fraction: 1)
            text.draw(at: CGPoint(x: offset, y: rect.midY - text.size().height / 2))
            return true
        }
    }

    private static let live = tinted(
        NSImage(named: "MeatboxStatusCompact")?.copy() as? NSImage, side: 16,
        color: NSColor(srgbRed: 183 / 255, green: 165 / 255, blue: 1, alpha: 1)
    )
    private static let stale = tinted(
        NSImage(systemSymbolName: "clock", accessibilityDescription: nil), side: 13,
        color: NSColor(srgbRed: 1, green: 209 / 255, blue: 124 / 255, alpha: 1)
    )
    private static let unavailable = tinted(
        NSImage(systemSymbolName: "questionmark.circle", accessibilityDescription: nil), side: 14,
        color: NSColor(srgbRed: 1, green: 147 / 255, blue: 143 / 255, alpha: 1)
    )

    private static func tinted(_ source: NSImage?, side: CGFloat, color: NSColor) -> NSImage? {
        guard let source else { return nil }
        return NSImage(size: CGSize(width: side, height: side), flipped: false) { rect in
            source.draw(in: rect)
            color.setFill()
            rect.fill(using: .sourceAtop)
            return true
        }
    }
}
