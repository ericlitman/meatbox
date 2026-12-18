import Foundation
import Observation

let rasterPixelBudget = 4096 * 4096

public protocol OrientedImage: Sendable {
    var orientedSize: PixelSize { get }
    func scaled(maxPixelSize: Int) -> Self
}

@MainActor @Observable
public final class VerifiedImageCache<Image: OrientedImage> {
    public typealias Verifier = @Sendable (PresentMedia) async throws -> PixelSize
    public typealias Loader = @Sendable (PresentMedia, _ maxPixelSize: Int) async throws -> Image

    public static var maxPixelSize: Double {
        2048
    }

    private static var pixelBudget: Double {
        Double(rasterPixelBudget)
    }

    private static var minimumShare: Double {
        512
    }

    public private(set) var images: [AttachmentId: Image] = [:]
    public private(set) var dimensions: [AttachmentId: PixelSize] = [:]
    public private(set) var failed: Set<AttachmentId> = []
    public private(set) var sourceRasters: Set<AttachmentId> = []
    public private(set) var fullResolutionUnavailable: Set<AttachmentId> = []
    public private(set) var fullResolutionId: AttachmentId?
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

    private static func longestSide(_ size: PixelSize) -> Int {
        Int(max(size.width, size.height).rounded(.up))
    }

    private var admittedSource: (id: AttachmentId, size: PixelSize)? {
        guard let id = fullResolutionId, retained.contains(id),
              !fullResolutionUnavailable.contains(id), let size = dimensions[id] else { return nil }
        let others = Double(retained.count - 1) * Self.minimumShare * Self.minimumShare
        guard size.width * size.height + others <= Self.pixelBudget else { return nil }
        return (id, size)
    }

    private func refusesSource(_ id: AttachmentId) -> Bool {
        id == fullResolutionId && retained.contains(id) && dimensions[id] != nil
            && admittedSource?.id != id
    }

    private func rasterLimit(for id: AttachmentId) -> Int {
        let source = admittedSource
        if let source, source.id == id {
            return Self.longestSide(source.size)
        }
        let reserved = source.map { $0.size.width * $0.size.height } ?? 0
        let sharing = Double(max(retained.count - (source == nil ? 0 : 1), 1))
        let share = ((Self.pixelBudget - reserved) / sharing).squareRoot()
        return Int(min(Self.maxPixelSize, share))
    }

    public func retain(only ids: Set<AttachmentId>, fullResolution: AttachmentId? = nil) {
        if fullResolution != fullResolutionId {
            fullResolutionId = fullResolution
            fullResolutionUnavailable = []
        }
        retained = ids
        images = images.filter { ids.contains($0.key) }
        limits = limits.filter { ids.contains($0.key) }
        sourceRasters.formIntersection(ids)
        fitBudget()
    }

    private func fitBudget() {
        for (id, image) in images {
            let limit = rasterLimit(for: id)
            if limits[id, default: 0] > limit {
                store(image.scaled(maxPixelSize: limit), for: id, limit: limit)
            }
        }
    }

    private func store(_ image: Image, for id: AttachmentId, limit: Int) {
        images[id] = image
        limits[id] = limit
        if limit >= Self.longestSide(image.orientedSize) {
            sourceRasters.insert(id)
        } else {
            sourceRasters.remove(id)
        }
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
        if id == fullResolutionId, dimensions[id] == nil {
            await verify(id, media: media)
        }
        if refusesSource(id) {
            fullResolutionUnavailable.insert(id)
        }
        fitBudget()
        let limit = rasterLimit(for: id)
        let fresh = images[id] != nil && limits[id] == limit
        guard !fresh, retained.contains(id) || dimensions[id] == nil else { return }
        let sourcePixels = admittedSource?.id == id
        rasterizing[id, default: 0] += 1
        defer { rasterizing[id] = rasterizing[id].flatMap { $0 > 1 ? $0 - 1 : nil } }
        let ticket = claim(id)
        do {
            let image = try await loader(media, limit)
            guard current(ticket, for: id) else { return }
            dimensions[id] = image.orientedSize
            if retained.contains(id) {
                let fitted = min(limit, rasterLimit(for: id))
                store(limit > fitted ? image.scaled(maxPixelSize: fitted) : image, for: id,
                      limit: fitted)
                fitBudget()
            }
            failed.remove(id)
        } catch {
            guard current(ticket, for: id) else { return }
            if sourcePixels {
                fullResolutionUnavailable.insert(id)
                await load(id, media: media)
            } else if images[id] == nil {
                failed.insert(id)
            }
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
