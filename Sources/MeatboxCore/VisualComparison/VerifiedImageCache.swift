import Foundation
import Observation

public protocol OrientedImage: Sendable {
    var orientedSize: PixelSize { get }
}

@MainActor @Observable
public final class VerifiedImageCache<Image: OrientedImage> {
    public typealias Loader = @Sendable (PresentMedia) async throws -> Image

    public private(set) var images: [AttachmentId: Image] = [:]
    public private(set) var dimensions: [AttachmentId: PixelSize] = [:]
    public private(set) var failed: Set<AttachmentId> = []
    @ObservationIgnored private let loader: Loader
    @ObservationIgnored private var loads: [AttachmentId: Task<Image, any Error>] = [:]

    public init(loader: @escaping Loader) {
        self.loader = loader
    }

    public var unverified: Set<AttachmentId> {
        failed.subtracting(dimensions.keys)
    }

    public func retain(only ids: Set<AttachmentId>) {
        images = images.filter { ids.contains($0.key) }
    }

    public func load(_ id: AttachmentId, media: PresentMedia, retaining: Bool) async {
        if images[id] != nil || (!retaining && dimensions[id] != nil) {
            failed.remove(id)
            return
        }
        let load = loads[id] ?? Task { [loader] in try await loader(media) }
        loads[id] = load
        defer {
            if loads[id] == load {
                loads[id] = nil
            }
        }
        do {
            let image = try await load.value
            dimensions[id] = image.orientedSize
            failed.remove(id)
            if retaining, !Task.isCancelled {
                images[id] = image
            }
        } catch {
            if images[id] == nil {
                failed.insert(id)
            }
        }
    }
}
