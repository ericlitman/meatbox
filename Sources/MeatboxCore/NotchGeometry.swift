import Foundation

public struct NotchGeometry: Equatable, Sendable {
    public enum Body: Equatable, Sendable {
        case collapsed, peek, pairing(details: Bool), inbox, detail, wide

        public var radius: CGFloat {
            switch self {
            case .collapsed: 11
            case .peek: 18
            case .pairing: 22
            case .inbox, .detail: 24
            case .wide: 28
            }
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
            CGSize(width: neck == nil ? 68 : width + 12, height: neck == nil ? 24 : 22)
        case .peek: CGSize(width: max(width + 48, 372), height: 100)
        case let .pairing(details): CGSize(width: 460, height: details ? 520 : 364)
        case .inbox: CGSize(width: 520, height: 600)
        case .detail: CGSize(width: 620, height: 680)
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

    public func detached(_ current: CGRect? = nil) -> CGRect {
        let width = min(visible.width, max(360, current?.width ?? 1080))
        let height = min(visible.height, max(320, current?.height ?? 760))
        let left = current?.minX ?? (visible.midX - width / 2)
        let bottom = current?.minY ?? (visible.midY - height / 2)
        return CGRect(x: max(visible.minX, min(left, visible.maxX - width)),
                      y: max(visible.minY, min(bottom, visible.maxY - height)),
                      width: width, height: height)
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
