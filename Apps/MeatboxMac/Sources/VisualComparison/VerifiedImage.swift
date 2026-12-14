import CryptoKit
import Foundation
@preconcurrency import ImageIO
import MeatboxCore

struct VerifiedImage: OrientedImage {
    struct Header {
        let source: CGImageSource
        let size: PixelSize
        let orientation: ExifOrientation
    }

    private static let rasterizer = Rasterizer()

    let pixels: CGImage
    let sourceSize: PixelSize
    let orientation: ExifOrientation

    var orientedSize: PixelSize {
        orientation.orientedSize(sourceSize)
    }

    static func verify(
        _ media: PresentMedia, from attachments: AttachmentStore
    ) async throws -> PixelSize {
        let bytes = try await attachments.data(for: media)
        try Task.checkCancellation()
        let header = try verify(bytes: bytes, media: media)
        return header.orientation.orientedSize(header.size)
    }

    static func load(
        _ media: PresentMedia, from attachments: AttachmentStore
    ) async throws -> Self {
        try await rasterizer.rasterize {
            try await attachments.data(for: media)
        } decode: { bytes in
            let header = try verify(bytes: bytes, media: media)
            try Task.checkCancellation()
            return try rasterize(header)
        }
    }

    static func verify(bytes: Data, media: PresentMedia) throws -> Header {
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard bytes.count == media.byteSize.value, media.digest.stringValue == "sha256:\(hash)",
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              let orientation = ExifOrientation(rawValue: info[kCGImagePropertyOrientation]
                  as? Int ?? 1) else { throw InboxError.invalidMedia }
        return Header(source: source, size: PixelSize(width: Double(width), height: Double(height)),
                      orientation: orientation)
    }

    private static func rasterize(_ header: Header) throws -> Self {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(header.size.width, header.size.height),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        let oriented = header.orientation.orientedSize(header.size)
        guard let pixels = CGImageSourceCreateThumbnailAtIndex(header.source, 0,
                                                               options as CFDictionary),
            Double(pixels.width) == oriented.width, Double(pixels.height) == oriented.height
        else { throw InboxError.invalidMedia }
        return Self(pixels: pixels, sourceSize: header.size, orientation: header.orientation)
    }
}
