import Foundation
import Observation

public protocol OrientedImage: Sendable {
    var orientedSize: PixelSize { get }
}

public actor Rasterizer {
    public init() {}

    public func rasterize<Output: Sendable>(
        fetch: @Sendable () async throws -> Data,
        decode: @Sendable (Data) throws -> Output
    ) async throws -> Output {
        let bytes = try await fetch()
        try Task.checkCancellation()
        return try decode(bytes)
    }
}

@MainActor @Observable
public final class VerifiedImageCache<Image: OrientedImage> {
    public typealias Verifier = @Sendable (PresentMedia) async throws -> PixelSize
    public typealias Loader = @Sendable (PresentMedia) async throws -> Image

    public private(set) var images: [AttachmentId: Image] = [:]
    public private(set) var dimensions: [AttachmentId: PixelSize] = [:]
    public private(set) var failed: Set<AttachmentId> = []
    private var rasterizing: [AttachmentId: Int] = [:]
    @ObservationIgnored private let verifier: Verifier
    @ObservationIgnored private let loader: Loader
    @ObservationIgnored private var retained: Set<AttachmentId> = []
    @ObservationIgnored private var tickets: [AttachmentId: UInt64] = [:]

    public init(verifier: @escaping Verifier, loader: @escaping Loader) {
        self.verifier = verifier
        self.loader = loader
    }

    convenience init(loader: @escaping Loader) {
        self.init(verifier: { try await loader($0).orientedSize }, loader: loader)
    }

    public var unverified: Set<AttachmentId> {
        failed
    }

    public func settled(_ id: AttachmentId) -> Bool {
        dimensions[id] != nil || failed.contains(id)
    }

    public func retain(only ids: Set<AttachmentId>) {
        retained = ids
        images = images.filter { ids.contains($0.key) }
    }

    public func verify(_ id: AttachmentId, media: PresentMedia) async {
        while !Task.isCancelled, !settled(id) {
            if rasterizing[id] != nil {
                await rasterizingChanges()
                continue
            }
            let ticket = claim(id)
            do {
                let size = try await verifier(media)
                guard current(ticket, for: id) else { continue }
                dimensions[id] = size
                failed.remove(id)
            } catch {
                guard current(ticket, for: id) else { continue }
                failed.insert(id)
            }
        }
    }

    public func load(_ id: AttachmentId, media: PresentMedia) async {
        if images[id] != nil || (!retained.contains(id) && dimensions[id] != nil) {
            return
        }
        rasterizing[id, default: 0] += 1
        defer { rasterizing[id] = rasterizing[id].flatMap { $0 > 1 ? $0 - 1 : nil } }
        let ticket = claim(id)
        do {
            let image = try await loader(media)
            guard current(ticket, for: id) else { return }
            dimensions[id] = image.orientedSize
            if retained.contains(id) {
                images[id] = image
            }
            failed.remove(id)
        } catch {
            guard current(ticket, for: id) else { return }
            failed.insert(id)
        }
    }

    private func claim(_ id: AttachmentId) -> UInt64 {
        let ticket = tickets[id, default: 0] + 1
        tickets[id] = ticket
        return ticket
    }

    private func current(_ ticket: UInt64, for id: AttachmentId) -> Bool {
        tickets[id] == ticket && !Task.isCancelled
    }

    private func rasterizingChanges() async {
        await withCheckedContinuation { continuation in
            withObservationTracking {
                _ = rasterizing
            } onChange: {
                continuation.resume()
            }
        }
    }
}
