import CryptoKit
import Foundation
@preconcurrency import ImageIO
import MeatboxCore

struct VerifiedImage: OrientedImage {
    let pixels: CGImage
    let sourceSize: PixelSize
    let orientation: ExifOrientation

    var orientedSize: PixelSize {
        orientation.orientedSize(sourceSize)
    }

    static func load(
        _ media: PresentMedia, from attachments: AttachmentStore
    ) async throws -> Self {
        let file = try await attachments.file(for: media)
        try Task.checkCancellation()
        return try decode(Data(contentsOf: file), media: media)
    }

    static func decode(_ bytes: Data, media: PresentMedia) throws -> Self {
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard bytes.count == media.byteSize.value, media.digest.stringValue == "sha256:\(hash)",
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              let orientation = ExifOrientation(rawValue: info[kCGImagePropertyOrientation]
                  as? Int ?? 1) else { throw InboxError.invalidMedia }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        let size = PixelSize(width: Double(width), height: Double(height))
        let oriented = orientation.orientedSize(size)
        guard let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              Double(pixels.width) == oriented.width, Double(pixels.height) == oriented.height
        else { throw InboxError.invalidMedia }
        return Self(pixels: pixels, sourceSize: size, orientation: orientation)
    }
}
