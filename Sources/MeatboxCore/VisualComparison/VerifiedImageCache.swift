import Foundation
import Observation

public protocol OrientedImage: Sendable {
    var orientedSize: PixelSize { get }
}

@MainActor @Observable
public final class VerifiedImageCache<Image: OrientedImage> {
    public typealias Verifier = @Sendable (PresentMedia) async throws -> PixelSize
    public typealias Loader = @Sendable (PresentMedia, _ maxPixelSize: Int) async throws -> Image

    private static var maxPixelSize: Double {
        2048
    }

    private static var pixelBudget: Double {
        4096 * 4096
    }

    public private(set) var images: [AttachmentId: Image] = [:]
    public private(set) var dimensions: [AttachmentId: PixelSize] = [:]
    public private(set) var failed: Set<AttachmentId> = []
    private var rasterizing: [AttachmentId: Int] = [:]
    @ObservationIgnored private let verifier: Verifier
    @ObservationIgnored private let loader: Loader
    @ObservationIgnored private var retained: Set<AttachmentId> = []
    @ObservationIgnored private var limits: [AttachmentId: Int] = [:]
    @ObservationIgnored private var tickets: [AttachmentId: UInt64] = [:]

    public init(verifier: @escaping Verifier, loader: @escaping Loader) {
        self.verifier = verifier
        self.loader = loader
    }

    public var unverified: Set<AttachmentId> {
        failed
    }

    public func settled(_ id: AttachmentId) -> Bool {
        dimensions[id] != nil || failed.contains(id)
    }

    private var rasterLimit: Int {
        let share = (Self.pixelBudget / Double(max(retained.count, 1))).squareRoot()
        return Int(min(Self.maxPixelSize, share))
    }

    public func retain(only ids: Set<AttachmentId>) {
        retained = ids
        images = images.filter { ids.contains($0.key) }
        limits = limits.filter { ids.contains($0.key) }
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
        let limit = rasterLimit
        let fresh = images[id] != nil && limits[id] == limit
        guard !fresh, retained.contains(id) || dimensions[id] == nil else { return }
        rasterizing[id, default: 0] += 1
        defer { rasterizing[id] = rasterizing[id].flatMap { $0 > 1 ? $0 - 1 : nil } }
        let ticket = claim(id)
        do {
            let image = try await loader(media, limit)
            guard current(ticket, for: id) else { return }
            dimensions[id] = image.orientedSize
            if retained.contains(id) {
                images[id] = image
                limits[id] = limit
            }
            failed.remove(id)
        } catch {
            guard current(ticket, for: id) else { return }
            images[id] = nil
            limits[id] = nil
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
