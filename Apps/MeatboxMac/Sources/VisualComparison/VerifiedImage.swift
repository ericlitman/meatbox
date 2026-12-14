import Foundation
import MeatboxCore

private actor DecodeGate {
    func run<Output: Sendable>(_ work: @Sendable () throws -> Output) throws -> Output {
        try Task.checkCancellation()
        return try work()
    }
}

extension VerifiedImage {
    private static let gate = DecodeGate()

    static func verify(
        _ media: PresentMedia, from attachments: AttachmentStore
    ) async throws -> PixelSize {
        let bytes = try await attachments.data(for: media)
        return try await gate.run { try VerifiedImage.verify(bytes, media: media) }
    }

    static func load(
        _ media: PresentMedia, maxPixelSize: Int, from attachments: AttachmentStore
    ) async throws -> Self {
        let bytes = try await attachments.data(for: media)
        return try await gate.run {
            try VerifiedImage.decode(bytes, media: media, maxPixelSize: maxPixelSize)
        }
    }
}
