import Foundation
@preconcurrency import ImageIO

public struct VerifiedImage: OrientedImage {
    public let pixels: CGImage
    public let sourceSize: PixelSize
    public let orientation: ExifOrientation

    public var orientedSize: PixelSize {
        orientation.orientedSize(sourceSize)
    }

    public var hasSourcePixels: Bool {
        max(pixels.width, pixels.height) >= Int(max(sourceSize.width, sourceSize.height))
    }

    public static func decode(_ data: Data) throws -> Self {
        try decode(CGImageSourceCreateWithData(data as CFData, Header.options))
    }

    public static func decode(_ file: URL) throws -> Self {
        try decode(CGImageSourceCreateWithURL(file as CFURL, Header.options))
    }

    private static func decode(_ source: CGImageSource?) throws -> Self {
        let header = try Header(source)
        let longest = max(header.size.width, header.size.height)
        let area = header.size.width * header.size.height
        let scale = min(1, (Double(rasterPixelBudget) / area).squareRoot())
        guard let pixels = header.raster(maxPixelSize: Int(longest * scale)) else {
            throw InboxError.invalidMedia
        }
        return Self(pixels: pixels, sourceSize: header.size, orientation: header.orientation)
    }

    public static func verify(_ file: URL, media: PresentMedia) throws -> PixelSize {
        let header = try Header(file, media: media)
        guard header.raster(maxPixelSize: 64) != nil else { throw InboxError.invalidMedia }
        return header.orientation.orientedSize(header.size)
    }

    public static func decode(
        _ file: URL, media: PresentMedia, maxPixelSize: Int
    ) throws -> Self {
        let header = try Header(file, media: media)
        guard let pixels = header.raster(maxPixelSize: maxPixelSize) else {
            throw InboxError.invalidMedia
        }
        return Self(pixels: pixels, sourceSize: header.size, orientation: header.orientation)
    }

    public func scaled(maxPixelSize: Int) -> Self {
        let longest = max(pixels.width, pixels.height)
        guard longest > maxPixelSize else { return self }
        let scale = Double(maxPixelSize) / Double(longest)
        let width = max(1, Int((Double(pixels.width) * scale).rounded()))
        let height = max(1, Int((Double(pixels.height) * scale).rounded()))
        let space = pixels.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
            ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return self }
        context.interpolationQuality = .high
        context.draw(pixels, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { return self }
        return Self(pixels: scaled, sourceSize: sourceSize, orientation: orientation)
    }
}

private struct Header {
    let source: CGImageSource
    let size: PixelSize
    let orientation: ExifOrientation

    static var options: CFDictionary {
        [kCGImageSourceShouldCache: false] as CFDictionary
    }

    init(_ file: URL, media: PresentMedia) throws {
        guard try BlobContent(file).matches(media) else { throw InboxError.invalidMedia }
        try self.init(CGImageSourceCreateWithURL(file as CFURL, Self.options))
    }

    init(_ source: CGImageSource?) throws {
        guard let source,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              let orientation = ExifOrientation(rawValue: info[kCGImagePropertyOrientation]
                  as? Int ?? 1) else { throw InboxError.invalidMedia }
        self.source = source
        size = PixelSize(width: Double(width), height: Double(height))
        self.orientation = orientation
    }

    func raster(maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
