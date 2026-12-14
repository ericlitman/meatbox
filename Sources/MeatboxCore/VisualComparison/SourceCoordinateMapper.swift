import Foundation

public struct PixelSize: Equatable, Sendable {
    public let width: Double
    public let height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    var valid: Bool {
        width.isFinite && height.isFinite && width > 0 && height > 0
    }
}

public struct ViewportPoint: Equatable, Sendable {
    public let horizontal: Double
    public let vertical: Double

    public init(x horizontal: Double, y vertical: Double) {
        self.horizontal = horizontal
        self.vertical = vertical
    }

    public static let zero = Self(x: 0, y: 0)
}

public struct NormalizedCrop: Equatable, Sendable {
    public let horizontal: Double
    public let vertical: Double
    public let width: Double
    public let height: Double

    public init(x horizontal: Double, y vertical: Double, width: Double, height: Double) {
        self.horizontal = horizontal
        self.vertical = vertical
        self.width = width
        self.height = height
    }

    public static let full = Self(x: 0, y: 0, width: 1, height: 1)

    var valid: Bool {
        horizontal >= 0 && vertical >= 0 && width > 0 && height > 0 && horizontal + width <= 1 &&
            vertical + height <= 1
    }
}

public enum ExifOrientation: Int, CaseIterable, Sendable {
    case upright = 1, upMirrored, down, downMirrored, leftMirrored, right, rightMirrored, left

    public func orientedSize(_ size: PixelSize) -> PixelSize {
        rawValue >= 5 ? PixelSize(width: size.height, height: size.width) : size
    }

    public func displayPoint(fromRaw point: NormalizedPoint) -> NormalizedPoint {
        let horizontal = point.horizontal
        let vertical = point.vertical
        switch self {
        case .upright: return point
        case .upMirrored: return point.reoriented(1 - horizontal, vertical)
        case .down: return point.reoriented(1 - horizontal, 1 - vertical)
        case .downMirrored: return point.reoriented(horizontal, 1 - vertical)
        case .leftMirrored: return point.reoriented(vertical, horizontal)
        case .right: return point.reoriented(1 - vertical, horizontal)
        case .rightMirrored: return point.reoriented(1 - vertical, 1 - horizontal)
        case .left: return point.reoriented(vertical, 1 - horizontal)
        }
    }

    public func rawPoint(fromDisplay point: NormalizedPoint) -> NormalizedPoint {
        switch self {
        case .right: Self.left.displayPoint(fromRaw: point)
        case .left: Self.right.displayPoint(fromRaw: point)
        default: displayPoint(fromRaw: point)
        }
    }
}

private extension NormalizedPoint {
    func reoriented(_ horizontal: Double, _ vertical: Double) -> Self {
        (try? Self(x: horizontal, y: vertical)) ?? self
    }
}

/// Pins and crops use the full post-EXIF image with a top-left origin.
public struct SourceCoordinateMapper: Sendable {
    public enum FitMode: Sendable {
        case fit, fill, actualPixels(displayScale: Double)
    }

    public let imageSize: PixelSize
    public let imageOrigin: ViewportPoint
    private let crop: NormalizedCrop
    private let viewport: PixelSize

    public init?(
        sourcePixelSize: PixelSize, exifOrientation: ExifOrientation,
        cropRectNormalized crop: NormalizedCrop = .full, viewportSize: PixelSize,
        fitMode: FitMode = .fit, zoomScale: Double = 1, panOffset: ViewportPoint = .zero
    ) {
        guard sourcePixelSize.valid, viewportSize.valid, crop.valid,
              (1 ... 8).contains(zoomScale) else { return nil }
        let size = exifOrientation.orientedSize(sourcePixelSize)
        let horizontal = viewportSize.width / (size.width * crop.width)
        let vertical = viewportSize.height / (size.height * crop.height)
        let scale: Double = switch fitMode {
        case .fit: min(horizontal, vertical)
        case .fill: max(horizontal, vertical)
        case let .actualPixels(displayScale): 1 / displayScale
        }
        let width = size.width * scale * zoomScale
        let height = size.height * scale * zoomScale
        imageSize = PixelSize(width: width, height: height)
        imageOrigin = ViewportPoint(
            x: viewportSize.width / 2 + panOffset
                .horizontal - width * (crop.horizontal + crop.width / 2),
            y: viewportSize.height / 2 + panOffset
                .vertical - height * (crop.vertical + crop.height / 2)
        )
        guard imageSize.valid, imageOrigin.horizontal.isFinite,
              imageOrigin.vertical.isFinite else { return nil }
        self.crop = crop
        viewport = viewportSize
    }

    public func sourceToViewport(_ point: NormalizedPoint) -> ViewportPoint {
        ViewportPoint(x: imageOrigin.horizontal + point.horizontal * imageSize.width,
                      y: imageOrigin.vertical + point.vertical * imageSize.height)
    }

    public func viewportToSource(_ point: ViewportPoint) -> NormalizedPoint? {
        guard (0 ... viewport.width).contains(point.horizontal),
              (0 ... viewport.height).contains(point.vertical)
        else { return nil }
        let left = imageOrigin.horizontal + crop.horizontal * imageSize.width
        let top = imageOrigin.vertical + crop.vertical * imageSize.height
        let right = imageOrigin.horizontal + (crop.horizontal + crop.width) * imageSize.width
        let bottom = imageOrigin.vertical + (crop.vertical + crop.height) * imageSize.height
        guard (left ... right).contains(point.horizontal), (top ... bottom).contains(point.vertical)
        else { return nil }
        return try? NormalizedPoint(
            x: min(1, max(0, (point.horizontal - imageOrigin.horizontal) / imageSize.width)),
            y: min(1, max(0, (point.vertical - imageOrigin.vertical) / imageSize.height))
        )
    }
}
