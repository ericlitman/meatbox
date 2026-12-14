import Foundation
import Observation
import os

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
    @ObservationIgnored private var retained: Set<AttachmentId> = []
    @ObservationIgnored private var decodes: [AttachmentId: Decode<Image>] = [:]

    public init(loader: @escaping Loader) {
        self.loader = loader
    }

    public var unverified: Set<AttachmentId> {
        failed
    }

    func waiters(for id: AttachmentId) -> Int {
        decodes[id]?.waiters ?? 0
    }

    public func retain(only ids: Set<AttachmentId>) {
        retained = ids
        images = images.filter { ids.contains($0.key) }
    }

    public func load(_ id: AttachmentId, media: PresentMedia) async {
        if images[id] != nil || (!retained.contains(id) && dimensions[id] != nil) {
            return
        }
        let decode = decodes[id].flatMap { $0.join() ? $0 : nil } ?? start(id, media: media)
        let result = await withTaskCancellationHandler {
            await decode.task.result
        } onCancel: {
            decode.leave()
        }
        if decodes[id] === decode {
            decodes[id] = nil
        }
        switch result {
        case let .success(image):
            dimensions[id] = image.orientedSize
            if retained.contains(id) {
                images[id] = image
            }
            failed.remove(id)
        case .failure where decode.task.isCancelled:
            return
        case .failure:
            if images[id] == nil {
                failed.insert(id)
            }
        }
    }

    private func start(_ id: AttachmentId, media: PresentMedia) -> Decode<Image> {
        let decode = Decode(task: Task { [loader] in try await loader(media) })
        decodes[id] = decode
        return decode
    }
}

private final class Decode<Image: Sendable>: Sendable {
    let task: Task<Image, any Error>
    private let count = OSAllocatedUnfairLock<Int?>(initialState: 1)

    init(task: Task<Image, any Error>) {
        self.task = task
    }

    var waiters: Int {
        count.withLock { $0 ?? 0 }
    }

    func join() -> Bool {
        count.withLock { count in
            guard let current = count else { return false }
            count = current + 1
            return true
        }
    }

    func leave() {
        let abandoned = count.withLock { count in
            guard let current = count else { return false }
            count = current > 1 ? current - 1 : nil
            return count == nil
        }
        if abandoned {
            task.cancel()
        }
    }
}
