import Foundation

public struct NotchGeometry: Equatable, Sendable {
    public static let detailWidth: CGFloat = 620

    public static let ordinaryHeightRange: ClosedRange<CGFloat> = 320 ... 680
    public static let visualWidthRange: ClosedRange<CGFloat> = 840 ... 1104
    public static let visualHeightRange: ClosedRange<CGFloat> = 480 ... 800

    public struct Visit: Equatable, Sendable {
        public let usableWidth: CGFloat
        public let body: Body
        public let size: CGSize

        public init(
            usableWidth: CGFloat, layout: DecisionCardPresentation.AttachedSize,
            measuredHeight: CGFloat
        ) {
            self.usableWidth = usableWidth
            body = layout.body
            size = layout.size(measuredHeight: measuredHeight)
        }

        public func fits(_ geometry: NotchGeometry, ear: CGFloat) -> Bool {
            usableWidth == geometry.available.width - 2 * ear
        }
    }

    public enum PeekStyle: Equatable, Sendable {
        case status, row
    }

    public enum Body: Equatable, Sendable {
        case collapsed, peek(PeekStyle), pairing(details: Bool), setup, inbox, detail, wide

        public var radius: CGFloat {
            switch self {
            case .collapsed: 10
            case .peek: 18
            case .pairing: 22
            case .setup, .inbox, .detail: 24
            case .wide: 28
            }
        }

        public var dismissesOnOutsideClick: Bool {
            switch self {
            case .setup, .pairing: false
            case .collapsed, .peek, .inbox, .detail, .wide: true
            }
        }

        public static func expandedEar(flat: Bool) -> CGFloat {
            flat ? 0 : 10
        }

        public func ear(flat: Bool) -> CGFloat {
            self == .collapsed ? (flat ? 0 : 6) : Self.expandedEar(flat: flat)
        }

        public func topRadius(flat: Bool) -> CGFloat {
            flat ? (self == .collapsed ? 12 : 14) : 0
        }
    }

    public let visible: CGRect
    public let top: CGFloat
    public let center: CGFloat
    public let neck: CGRect?
    public let scale: CGFloat
    private var hotZone = CGRect.zero

    public init(
        frame: CGRect, visible: CGRect, scale: CGFloat, inset: CGFloat,
        left: CGRect?, right: CGRect?
    ) {
        self.visible = visible
        self.scale = scale > 0 ? scale : 1
        let base = min(frame.maxY - inset, visible.maxY)
        let fits = visible.width >= 392 && base - visible.minY >= 336
        let validLeft = left.map { $0.maxX >= frame.minX } == true
        let validRight = right.map { $0.minX <= frame.maxX } == true
        let notched = validLeft && validRight && fits && inset > 0
        if let left, let right, notched, left.maxX < right.minX {
            top = base
            center = (left.maxX + right.minX) / 2
            neck = CGRect(x: left.maxX, y: base, width: right.minX - left.maxX,
                          height: frame.maxY - inset - base)
        } else {
            top = visible.maxY - 6
            center = frame.midX
            neck = nil
        }
        guard !self.frame(for: .inbox).isEmpty else { return }
        let span = neck ?? self.frame(for: .collapsed)
        let bottom = neck == nil ? min(visible.maxY, frame.maxY - 1) : top
        hotZone = CGRect(x: span.minX, y: bottom, width: span.width, height: frame.maxY - bottom)
    }

    public func hotZoneContains(_ point: CGPoint) -> Bool {
        point.x >= hotZone.minX && point.x < hotZone.maxX &&
            point.y > hotZone.minY && point.y <= hotZone.maxY
    }

    public var available: CGSize {
        CGSize(width: max(0, visible.width - 32), height: max(0, top - visible.minY - 16))
    }

    public var constrained: Bool {
        available.width < 360 || available.height < 320
    }

    public var bridge: CGRect? {
        guard let neck, neck.height > 0 else { return nil }
        return aligned(neck)
    }

    public func frame(for body: Body) -> CGRect {
        let width = neck?.width ?? 0
        let size = switch body {
        case .collapsed:
            CGSize(width: neck == nil ? 68 : width + 12, height: 28)
        case let .peek(style):
            CGSize(
                width: neck == nil ? 396 : max(width + 48, 416),
                height: style == .status ? 86 : 96
            )
        case let .pairing(details): CGSize(width: 460, height: details ? 520 : 364)
        case .setup: CGSize(width: 536 + 2 * body.ear(flat: neck == nil), height: 280)
        case .inbox: CGSize(width: 520, height: 600)
        case .detail: CGSize(width: Self.detailWidth, height: 680)
        case .wide: CGSize(width: 1104, height: 800)
        }
        return frame(size: size)
    }

    public func frame(size: CGSize) -> CGRect {
        let width = min(available.width, max(0, size.width))
        let height = min(available.height, max(0, size.height))
        let origin = max(visible.minX + 16, min(center - width / 2, visible.maxX - 16 - width))
        return aligned(CGRect(x: origin, y: top - height, width: width, height: height))
    }

    public func detached(_ current: CGRect? = nil, setup: Bool = false) -> CGRect {
        let width = min(visible.width, max(360, current?.width ?? (setup ? 560 : 1080)))
        let height = min(visible.height, max(320, current?.height ?? 760))
        let left = current?.minX ?? (visible.midX - width / 2)
        let bottom = current?.minY ?? (visible.midY - height / 2)
        return CGRect(x: max(visible.minX, min(left, visible.maxX - width)),
                      y: max(visible.minY, min(bottom, visible.maxY - height)),
                      width: width, height: height)
    }

    public func envelope(
        from start: CGRect, to target: CGRect
    ) -> (panel: CGRect, decoration: CGRect) {
        let panel = start.union(target)
        let shadow = panel.insetBy(dx: -36, dy: -18).offsetBy(dx: 0, dy: -18)
        return (panel, shadow.union(bridge ?? .null))
    }

    private func aligned(_ rect: CGRect) -> CGRect {
        func pixel(_ value: CGFloat) -> CGFloat {
            (value * scale).rounded() / scale
        }
        let left = pixel(rect.minX)
        let bottom = pixel(rect.minY)
        return CGRect(x: left, y: bottom, width: pixel(rect.maxX) - left,
                      height: pixel(rect.maxY) - bottom)
    }
}

public struct NotchShapeState: Equatable, Sendable {
    public var ear: CGFloat
    public var bottomRadius: CGFloat
    public var topRadius: CGFloat

    public var flat: Bool {
        topRadius > 0
    }

    public init(_ body: NotchGeometry.Body, flat: Bool) {
        ear = body.ear(flat: flat)
        topRadius = body.topRadius(flat: flat)
        bottomRadius = flat && body == .collapsed ? 12 : body.radius
    }
}

#if canImport(CoreGraphics)
    import CoreGraphics

    public extension NotchGeometry {
        static func outline(
            in rect: CGRect, ear: CGFloat, bottomRadius: CGFloat, topRadius: CGFloat
        ) -> CGPath {
            let path = CGMutablePath()
            guard !rect.isEmpty else { return path }
            let ear = min(max(0, ear), rect.width / 2, rect.height / 2)
            let upper = ear > 0 ? 0 : min(max(0, topRadius), rect.width / 2, rect.height / 2)
            let inner = max(0, rect.width - 2 * ear)
            let lower = min(max(0, bottomRadius), inner / 2, max(0, rect.height - ear - upper))
            let left = rect.minX + ear
            let right = rect.maxX - ear
            let top = rect.maxY
            let bottom = rect.minY
            let tangent = 4 * (sqrt(CGFloat(2)) - 1) / 3
            path.move(to: CGPoint(x: rect.minX + upper, y: top))
            path.addLine(to: CGPoint(x: rect.maxX - upper, y: top))
            if ear > 0 {
                path.addQuadCurve(to: CGPoint(x: right, y: top - ear),
                                  control: CGPoint(x: right, y: top))
            } else {
                path.addCurve(to: CGPoint(x: right, y: top - upper),
                              control1: CGPoint(x: right - upper + tangent * upper, y: top),
                              control2: CGPoint(x: right, y: top - upper + tangent * upper))
            }
            path.addLine(to: CGPoint(x: right, y: bottom + lower))
            path.addCurve(to: CGPoint(x: right - lower, y: bottom),
                          control1: CGPoint(x: right, y: bottom + lower - tangent * lower),
                          control2: CGPoint(x: right - lower + tangent * lower, y: bottom))
            path.addLine(to: CGPoint(x: left + lower, y: bottom))
            path.addCurve(to: CGPoint(x: left, y: bottom + lower),
                          control1: CGPoint(x: left + lower - tangent * lower, y: bottom),
                          control2: CGPoint(x: left, y: bottom + lower - tangent * lower))
            path.addLine(to: CGPoint(x: left, y: top - ear - upper))
            if ear > 0 {
                path.addQuadCurve(to: CGPoint(x: rect.minX, y: top),
                                  control: CGPoint(x: left, y: top))
            } else {
                path.addCurve(to: CGPoint(x: left + upper, y: top),
                              control1: CGPoint(x: left, y: top - upper + tangent * upper),
                              control2: CGPoint(x: left + upper - tangent * upper, y: top))
            }
            path.closeSubpath()
            return path
        }
    }
#endif
