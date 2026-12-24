import AppKit
import MeatboxCore

// swiftlint:disable file_length

final class NotchPanel: NSPanel {
    private static let decorationIdentifier = "com.meatbox.notch-decoration"
    let body = NotchBodyView()
    private let decoration = NSWindow(contentRect: .zero, styleMask: .borderless,
                                      backing: .buffered, defer: true)
    private let shadow = CALayer()
    private let bridge = CALayer()
    private weak var host: NSView?
    private var current = NotchMotion.State(size: .zero, shape: .init(.collapsed, flat: true))
    var motion: NotchMotion?
    var driver: CADisplayLink?
    private var envelope: NotchLayout?
    private var shadowTarget: NotchLayout?
    private var inside = false
    var hover: (() -> Void)?
    var didSettle: (() -> Void)?
    var visiting = false {
        didSet { updatePointer() }
    }

    override var canBecomeKey: Bool {
        visiting
    }

    var mark: NSButton {
        body.mark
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
        acceptsMouseMovedEvents = true
        allowsToolTipsWhenApplicationIsInactive = true
        decoration.ignoresMouseEvents = true
        decoration.identifier = NSUserInterfaceItemIdentifier(Self.decorationIdentifier)
        decoration.collectionBehavior = collectionBehavior
        decoration.level = level
        decoration.contentView?.wantsLayer = true
        decoration.contentView?.layer?.addSublayer(shadow)
        decoration.contentView?.layer?.addSublayer(bridge)
        shadow.shadowColor = NSColor.black.cgColor
        shadow.shadowOffset = CGSize(width: 0, height: -6)
        shadow.shadowRadius = 18
        shadow.shadowOpacity = 0.22
        shadow.opacity = 0
        bridge.backgroundColor = NSColor.black.cgColor
        for window in [self, decoration] {
            window.hasShadow = false
            window.isOpaque = false
            window.backgroundColor = .clear
        }
    }

    static func isDecorationWindow(_ window: NSWindow) -> Bool {
        window.identifier?.rawValue == decorationIdentifier
    }

    override func orderOut(_ sender: Any?) {
        stopLink()
        envelope = nil
        shadowTarget = nil
        inside = false
        dropOutgoing()
        hideDecoration()
        super.orderOut(sender)
    }

    func relinquishKey() {
        guard isKeyWindow else { return }
        captureMotion()
        super.orderOut(nil)
        orderFrontRegardless()
    }

    private func captureMotion() {
        if let motion {
            current = motion.sample(at: CACurrentMediaTime()) ?? motion.target
        }
        stopLink()
    }

    func animate(to layout: NotchLayout, host: NSView?, from prior: NotchGeometry.Body) {
        captureMotion()
        self.host = host
        let showing = !isVisible
        let geometry = layout.geometry
        let flat = geometry.neck == nil
        let changed = envelope?.displayID != layout.displayID ||
            envelope?.geometry.scale != geometry.scale || current.shape.flat != flat
        if showing {
            dropOutgoing()
            let mode = layout.reduced ? layout.mode : .collapsed
            current = NotchMotion.State(size: geometry.frame(for: mode).size,
                                        shape: .init(mode, flat: flat), opacity: 0)
        } else if changed {
            dropOutgoing()
            current = NotchMotion.State(size: current.size, shape: .init(layout.mode, flat: flat),
                                        opacity: current.opacity, content: current.content)
        }
        let replacing = layout.mode != .collapsed && current.shadowOpacity > 0 &&
            !matchesShadow(layout)
        let transition = NotchMotion(from: current, to: layout, prior: prior,
                                     replacingShadow: replacing)
        motion = transition
        withoutActions {
            let mode: EnvelopeFit = showing || changed ? .reset : .grow
            applyEnvelope(from: transition.bounds, to: layout, mode: mode)
            if showing || layout.mode == .collapsed {
                mark.frame = convertFromScreen(geometry.frame(for: .collapsed))
            }
            mark.isHidden = layout.hideCollapsed
            if layout.mode != .collapsed {
                host?.frame = convertFromScreen(layout.frame)
                host?.isHidden = false
            } else if showing {
                host?.isHidden = true
            }
            prepareOutgoing(transition)
            if !replacing {
                installShadow(layout)
            }
            render(transition.start, transition: transition)
            if showing {
                orderFrontRegardless()
            }
            if decoration.parent == nil {
                addChildWindow(decoration, ordered: .below)
            }
        }
        startLink()
    }

    func draw(_ state: NotchMotion.State, transition: NotchMotion) {
        withoutActions {
            if state.usesTargetShadow, !current.usesTargetShadow {
                installShadow(transition.layout)
            }
            render(state, transition: transition)
        }
    }

    func settle(_ transition: NotchMotion) {
        let layout = transition.layout
        let target = transition.target
        let completion = didSettle
        withoutActions {
            if layout.mode == .collapsed, !layout.hidden {
                applyEnvelope(from: layout.frame, to: layout, mode: .fit)
            }
            installShadow(layout)
            render(target, transition: transition)
            normalize(layout.frame)
            dropOutgoing()
            host?.isHidden = target.content == 0
            mark.isHidden = layout.hideCollapsed || target.content == 1
            if layout.hidden {
                orderOut(nil)
            } else {
                if target.content == 0, layout.geometry.bridge == nil {
                    hideDecoration()
                }
                updatePointer()
            }
        }
        completion?()
    }

    func prepareDetach() {
        captureMotion()
        dropOutgoing()
        withoutActions {
            if let envelope {
                normalize(envelope.frame)
            }
            host?.layer?.opacity = 1
            host = nil
        }
    }

    private func normalize(_ frame: CGRect) {
        let local = convertFromScreen(frame)
        mark.layer?.transform = CATransform3DIdentity
        host?.layer?.transform = CATransform3DIdentity
        mark.frame = local
        host?.frame = local
    }

    private func render(_ state: NotchMotion.State, transition: NotchMotion) {
        current = state
        let geometry = transition.layout.geometry
        let rect = geometry.frame(size: state.size).intersection(transition.bounds)
        let local = convertFromScreen(rect)
        let shape = state.shape
        body.layer?.opacity = Float(state.opacity)
        body.maskLayer.path = NotchBodyView.outline(in: local, ear: shape.ear,
                                                    bottomRadius: shape.bottomRadius,
                                                    topRadius: shape.topRadius)
        shadow.opacity = Float(state.shadowOpacity)
        let outgoing = body.outgoing
        outgoing.opacity = Float(state.outgoing)
        if state.outgoing > 0 {
            outgoing.position = CGPoint(x: local.midX, y: local.maxY - outgoing.bounds.height / 2)
        }
        bridge.opacity = Float(state.opacity)
        mark.layer?.opacity = Float(1 - state.content)
        mark.layer?.transform = CATransform3DMakeTranslation(
            local.midX - mark.frame.midX, local.midY - mark.frame.midY, 0
        )
        if let host, !host.isHidden {
            host.layer?.opacity = Float(state.content)
            host.layer?.transform = CATransform3DMakeTranslation(
                local.midX - host.frame.midX, local.maxY - host.frame.maxY + state.slide, 0
            )
        }
        updatePointer()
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
    var awaitingCrossfade: Bool {
        motion == nil && current.outgoing > 0
    }

    func captureOutgoing(_ host: NSView) {
        let state = motion.map { $0.sample(at: CACurrentMediaTime()) ?? $0.target } ?? current
        guard isVisible, host.superview === body, !host.isHidden,
              state.content > 0 || state.outgoing > 0 else { return }
        var live: CGImage?
        if state.content > 0, let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            live = rep.cgImage
        }
        let scale = max(backingScaleFactor, 1)
        var installed = false
        withoutActions {
            installed = body.installOutgoing(live, size: host.bounds.size, state: state,
                                             scale: scale)
        }
        guard installed else { return }
        captureMotion()
        current.outgoing = 1
    }

    private func prepareOutgoing(_ transition: NotchMotion) {
        guard current.outgoing > 0 else { return }
        body.sizeOutgoing(to: convertFromScreen(transition.bounds).size)
    }

    private enum EnvelopeFit {
        case grow, reset, fit
    }

    private func applyEnvelope(from start: CGRect, to layout: NotchLayout, mode: EnvelopeFit) {
        let needed = layout.geometry.envelope(from: start, to: layout.frame)
        let panelFrame = mode == .grow ? frame.union(needed.panel) : needed.panel
        let outer = mode == .grow ? decoration.frame.union(needed.decoration) : needed.decoration
        if mode == .reset || frame != panelFrame {
            setFrame(panelFrame, display: false)
            body.frame = contentView?.bounds ?? .zero
            body.maskLayer.frame = body.bounds
        }
        if mode == .reset || decoration.frame != outer {
            decoration.setFrame(outer, display: false)
            if let shadowTarget {
                shadow.frame = decoration.convertFromScreen(shadowTarget.frame)
            }
        }
        bridge.frame = layout.geometry.bridge.map { decoration.convertFromScreen($0) } ?? .zero
        envelope = layout
    }

    private func matchesShadow(_ layout: NotchLayout) -> Bool {
        guard let shadowTarget else { return false }
        return shadowTarget.displayID == layout.displayID && shadowTarget.frame == layout.frame &&
            shadowTarget.mode.radius == layout.mode.radius &&
            (shadowTarget.geometry.neck == nil) == (layout.geometry.neck == nil)
    }

    private func installShadow(_ layout: NotchLayout) {
        guard layout.mode != .collapsed, !matchesShadow(layout) else { return }
        shadow.opacity = 0
        shadow.frame = decoration.convertFromScreen(layout.frame)
        let shape = NotchShapeState(layout.mode, flat: layout.geometry.neck == nil)
        shadow.shadowPath = NotchBodyView.outline(in: shadow.bounds, ear: shape.ear,
                                                  bottomRadius: shape.bottomRadius,
                                                  topRadius: shape.topRadius)
        shadowTarget = layout
    }

    private func dropOutgoing() {
        current.outgoing = 0
        withoutActions {
            body.clearOutgoing()
        }
    }

    func bodyContainsScreenPoint(_ point: CGPoint) -> Bool {
        bodyContains(convertPoint(fromScreen: point))
    }

    @discardableResult
    func updatePointer(at point: CGPoint = NSEvent.mouseLocation) -> Bool {
        let over = bodyContainsScreenPoint(point)
        let settledCollapsedPointerOutside = motion == nil && isVisible && !mark.isHidden &&
            envelope?.mode == .collapsed && frame == envelope?.frame && !frame.contains(point)
        let ignore = !visiting && !settledCollapsedPointerOutside && !over &&
            NSEvent.pressedMouseButtons == 0
        if ignoresMouseEvents != ignore {
            ignoresMouseEvents = ignore
        }
        guard inside != over else { return over }
        inside = over
        Task { [weak self] in
            guard let self, isVisible, inside == over else { return }
            hover?()
        }
        return over
    }

    func bodyContains(_ point: CGPoint) -> Bool {
        body.bodyContains(body.convert(point, from: nil))
    }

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
        NSImage(named: "MeatboxStatus")?.copy() as? NSImage, side: 16,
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
