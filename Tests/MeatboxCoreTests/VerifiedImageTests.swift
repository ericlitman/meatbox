import CryptoKit
import Foundation
@preconcurrency import ImageIO
@testable import MeatboxCore
import Testing

private func encoded(
    _ type: String, width: Int, height: Int, orientation: ExifOrientation = .upright
) throws -> Data {
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = try #require(context.makeImage())
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, type as CFString, 1, nil))
    let properties = [kCGImagePropertyOrientation: orientation.rawValue] as CFDictionary
    CGImageDestinationAddImage(destination, image, properties)
    try #require(CGImageDestinationFinalize(destination))
    return data as Data
}

private func media(for bytes: Data) throws -> PresentMedia {
    let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    let count = try JSONDecoder().decode(MediaCount.self, from: Data("\(bytes.count)".utf8))
    return try PresentMedia(digest: ContentDigest("sha256:" + hash), byteSize: count)
}

private func stored(_ bytes: Data) throws -> URL {
    let file = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    try bytes.write(to: file)
    return file
}

private func headerOnlyPNG() -> Data {
    func crc(_ bytes: [UInt8]) -> [UInt8] {
        var value: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            value ^= UInt32(byte)
            for _ in 0 ..< 8 {
                value = value & 1 == 1 ? (value >> 1) ^ 0xEDB8_8320 : value >> 1
            }
        }
        return bigEndian(~value)
    }
    func bigEndian(_ value: UInt32) -> [UInt8] {
        [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
    }
    func chunk(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        let body = Array(type.utf8) + payload
        return bigEndian(UInt32(payload.count)) + body + crc(body)
    }
    let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    let header = bigEndian(300) + bigEndian(200) + [8, 2, 0, 0, 0]
    return Data(signature + chunk("IHDR", header) + chunk("IEND", []))
}

@MainActor @Test func undecodableSideFailsVerification() async throws {
    let bytes = headerOnlyPNG()
    let media = try media(for: bytes)
    let file = try stored(bytes)
    defer { try? FileManager.default.removeItem(at: file) }
    #expect(throws: InboxError.invalidMedia) { try VerifiedImage.verify(file, media: media) }
    let cache = VerifiedImageCache<VerifiedImage>(verifier: { media in
        try VerifiedImage.verify(file, media: media)
    }, loader: { media, limit in
        try VerifiedImage.decode(file, media: media, maxPixelSize: limit)
    })
    let id = try AttachmentId("image-a")
    await cache.verify(id, media: media)
    #expect(cache.failed == [id])
    #expect(cache.dimensions[id] == nil)
}

@Test func largeImageDecodesBoundedRasterWithSourceSize() throws {
    let bytes = try encoded("public.jpeg", width: 6000, height: 3000, orientation: .right)
    let media = try media(for: bytes)
    let file = try stored(bytes)
    defer { try? FileManager.default.removeItem(at: file) }
    #expect(try VerifiedImage.verify(file, media: media) == PixelSize(width: 3000, height: 6000))
    let image = try VerifiedImage.decode(file, media: media, maxPixelSize: 2048)
    #expect(image.pixels.width == 1024)
    #expect(image.pixels.height == 2048)
    #expect(image.sourceSize == PixelSize(width: 6000, height: 3000))
    #expect(image.orientation == .right)
    #expect(image.orientedSize == PixelSize(width: 3000, height: 6000))
}

@Test func tamperedBytesFailVerification() throws {
    let bytes = try encoded("public.png", width: 40, height: 30)
    let media = try media(for: bytes)
    let file = try stored(bytes)
    defer { try? FileManager.default.removeItem(at: file) }
    #expect(try VerifiedImage.verify(file, media: media) == PixelSize(width: 40, height: 30))
    var tampered = bytes
    tampered[tampered.count - 20] ^= 0xFF
    let changed = try stored(tampered)
    defer { try? FileManager.default.removeItem(at: changed) }
    #expect(throws: InboxError.invalidMedia) { try VerifiedImage.verify(changed, media: media) }
}
