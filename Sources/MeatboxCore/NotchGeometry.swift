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
    private let scale: CGFloat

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
            CGSize(width: neck == nil ? 68 : width + 12, height: neck == nil ? 24 : 20)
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
    public private(set) var ear: CGFloat
    public private(set) var bottomRadius: CGFloat
    public private(set) var topRadius: CGFloat
    public private(set) var shadowOpacity: CGFloat

    public var flat: Bool {
        topRadius > 0
    }

    public init(_ body: NotchGeometry.Body, flat: Bool) {
        ear = body.ear(flat: flat)
        topRadius = body.topRadius(flat: flat)
        bottomRadius = flat && body == .collapsed ? 12 : body.radius
        shadowOpacity = body == .collapsed ? 0 : 0.22
    }

    public func interpolated(to target: Self, progress: CGFloat, size: CGSize) -> Self {
        let unit = min(1, max(0, progress))
        let limit = max(0, min(size.width, size.height) / 2)
        func blend(_ key: KeyPath<Self, CGFloat>) -> CGFloat {
            self[keyPath: key] * (1 - unit) + target[keyPath: key] * unit
        }
        let entry = flat == target.flat ? (ear: blend(\.ear), top: blend(\.topRadius)) :
            (ear: target.ear, top: target.topRadius)
        var shape = self
        shape.ear = min(limit, entry.ear)
        shape.bottomRadius = min(limit, blend(\.bottomRadius))
        shape.topRadius = min(limit, entry.top)
        shape.shadowOpacity = blend(\.shadowOpacity)
        return shape
    }
}
