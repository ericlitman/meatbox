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
}

/// Pins and crops use the full post-EXIF image with a top-left origin.
public struct SourceCoordinateMapper: Equatable, Sendable {
    public enum FitMode: Sendable {
        case fit, fill(minimumScale: Double), actualPixels(displayScale: Double)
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
        guard sourcePixelSize.valid, viewportSize.valid, crop.valid, zoomScale > 0,
              zoomScale.isFinite else { return nil }
        let size = exifOrientation.orientedSize(sourcePixelSize)
        let horizontal = viewportSize.width / (size.width * crop.width)
        let vertical = viewportSize.height / (size.height * crop.height)
        let scale: Double = switch fitMode {
        case .fit: min(horizontal, vertical)
        case let .fill(minimumScale): max(horizontal, vertical, minimumScale)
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

    public static func clampedPanOffset(
        focus: NormalizedPoint, imageSize: PixelSize, viewportSize: PixelSize
    ) -> ViewportPoint {
        func offset(_ image: Double, _ viewport: Double, _ focus: Double) -> Double {
            guard image > viewport else { return 0 }
            let limit = (image - viewport) / 2
            return min(limit, max(-limit, image * (0.5 - focus)))
        }
        return ViewportPoint(
            x: offset(imageSize.width, viewportSize.width, focus.horizontal),
            y: offset(imageSize.height, viewportSize.height, focus.vertical)
        )
    }

    public var viewportCenter: NormalizedPoint {
        NormalizedPoint(
            clampingX: (viewport.width / 2 - imageOrigin.horizontal) / imageSize.width,
            y: (viewport.height / 2 - imageOrigin.vertical) / imageSize.height
        )
    }

    public func panning(
        _ focus: NormalizedPoint, from start: NormalizedPoint, by translation: ViewportPoint
    ) -> NormalizedPoint {
        func axis(
            _ focus: Double, _ start: Double, _ delta: Double, _ image: Double, _ viewport: Double
        ) -> Double {
            image > viewport ? start - delta / image : focus
        }
        return NormalizedPoint(
            clampingX: axis(focus.horizontal, start.horizontal, translation.horizontal,
                            imageSize.width, viewport.width),
            y: axis(focus.vertical, start.vertical, translation.vertical,
                    imageSize.height, viewport.height)
        )
    }

    public func sourceToViewport(_ point: NormalizedPoint) -> ViewportPoint {
        ViewportPoint(x: imageOrigin.horizontal + point.horizontal * imageSize.width,
                      y: imageOrigin.vertical + point.vertical * imageSize.height)
    }

    /// The marked area, or nil when the drag starts off the displayed image. A drag with no
    /// width or no height marks its start.
    public func markArea(from start: ViewportPoint, to end: ViewportPoint) -> ImageMark.Area? {
        guard let origin = viewportToSource(start) else { return nil }
        let left = max(0, imageOrigin.horizontal + crop.horizontal * imageSize.width)
        let top = max(0, imageOrigin.vertical + crop.vertical * imageSize.height)
        let right = min(viewport.width,
                        imageOrigin.horizontal + (crop.horizontal + crop.width) * imageSize.width)
        let bottom = min(viewport.height,
                         imageOrigin.vertical + (crop.vertical + crop.height) * imageSize.height)
        let corner = viewportToSource(ViewportPoint(x: min(right, max(left, end.horizontal)),
                                                    y: min(bottom, max(top, end.vertical))))
        let box = corner.flatMap { corner in
            try? NormalizedBox(x: min(origin.horizontal, corner.horizontal),
                               y: min(origin.vertical, corner.vertical),
                               width: abs(origin.horizontal - corner.horizontal),
                               height: abs(origin.vertical - corner.vertical))
        }
        return box.map(ImageMark.Area.box) ?? .point(origin)
    }

    public func viewportToSource(_ point: ViewportPoint) -> NormalizedPoint? {
        let rounding = 1e-6
        func within(_ position: Double, _ start: Double, _ end: Double) -> Bool {
            (start - rounding ... end + rounding).contains(position)
        }
        guard within(point.horizontal, 0, viewport.width),
              within(point.vertical, 0, viewport.height)
        else { return nil }
        let left = imageOrigin.horizontal + crop.horizontal * imageSize.width
        let top = imageOrigin.vertical + crop.vertical * imageSize.height
        let right = imageOrigin.horizontal + (crop.horizontal + crop.width) * imageSize.width
        let bottom = imageOrigin.vertical + (crop.vertical + crop.height) * imageSize.height
        guard within(point.horizontal, left, right), within(point.vertical, top, bottom)
        else { return nil }
        return try? NormalizedPoint(
            x: min(1, max(0, (point.horizontal - imageOrigin.horizontal) / imageSize.width)),
            y: min(1, max(0, (point.vertical - imageOrigin.vertical) / imageSize.height))
        )
    }
}
