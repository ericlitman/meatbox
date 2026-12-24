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
        let lease = try await attachments.lease(for: media)
        return try await gate.run {
            try withExtendedLifetime(lease) { try VerifiedImage.verify(lease.url, media: media) }
        }
    }

    static func load(_ source: InspectableImage.Source) async throws -> Self {
        switch source {
        case let .data(data): return try await gate.run { try decode(data) }
        case let .file(file): return try await gate.run { try decode(file) }
        case let .media(media, attachments):
            let lease = try await attachments.lease(for: media)
            return try await gate.run {
                try withExtendedLifetime(lease) { try decode(lease.url) }
            }
        }
    }

    static func load(
        _ media: PresentMedia, maxPixelSize: Int, from attachments: AttachmentStore
    ) async throws -> Self {
        let lease = try await attachments.lease(for: media)
        return try await gate.run {
            try withExtendedLifetime(lease) {
                try VerifiedImage.decode(lease.url, media: media, maxPixelSize: maxPixelSize)
            }
        }
    }
}
