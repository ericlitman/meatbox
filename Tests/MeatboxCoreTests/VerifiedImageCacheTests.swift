import Foundation
@testable import MeatboxCore
import Testing

private struct TestImage: OrientedImage {
    let orientedSize: PixelSize
}

private actor Gate {
    private(set) var calls = 0
    private(set) var cancellations = 0
    private var entered = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?

    func enter() async {
        calls += 1
        entered = true
        arrival?.resume()
        arrival = nil
        await withCheckedContinuation { release = $0 }
        if Task.isCancelled {
            cancellations += 1
        }
    }

    func waitForEntry() async {
        guard !entered else { return }
        await withCheckedContinuation { arrival = $0 }
    }

    func open() {
        release?.resume()
        release = nil
    }
}

private actor Script {
    private var outcomes: [Bool]

    init(_ outcomes: [Bool]) {
        self.outcomes = outcomes
    }

    func next() throws -> TestImage {
        guard !outcomes.isEmpty, outcomes.removeFirst() else { throw InboxError.invalidMedia }
        return TestImage(orientedSize: imageSize)
    }
}

private func media() throws -> PresentMedia {
    let digest = try ContentDigest("sha256:" + String(repeating: "c", count: 64))
    let count = try JSONDecoder().decode(MediaCount.self, from: Data("42".utf8))
    return PresentMedia(digest: digest, byteSize: count)
}

private let imageSize = PixelSize(width: 4, height: 3)

@MainActor private func gated(_ gate: Gate) -> VerifiedImageCache<TestImage> {
    VerifiedImageCache { _ in
        await gate.enter()
        try Task.checkCancellation()
        return TestImage(orientedSize: imageSize)
    }
}

@MainActor private func joined(
    _ count: Int, _ cache: VerifiedImageCache<TestImage>, _ id: AttachmentId
) async {
    while cache.waiters(for: id) < count {
        await Task.yield()
    }
}

@MainActor @Test func concurrentLoadsShareOneDecode() async throws {
    let gate = Gate()
    let cache = gated(gate)
    let id = try AttachmentId("image-a")
    let media = try media()
    cache.retain(only: [id])
    let shown = Task { await cache.load(id, media: media) }
    await gate.waitForEntry()
    let checked = Task { await cache.load(id, media: media) }
    await joined(2, cache, id)
    await gate.open()
    await shown.value
    await checked.value
    #expect(await gate.calls == 1)
    #expect(cache.images[id] != nil)
    #expect(cache.failed.isEmpty)
}

@MainActor @Test func lastWaiterCancellationCancelsDecode() async throws {
    let gate = Gate()
    let cache = gated(gate)
    let id = try AttachmentId("image-a")
    let media = try media()
    cache.retain(only: [id])
    let shown = Task { await cache.load(id, media: media) }
    await gate.waitForEntry()
    shown.cancel()
    #expect(cache.waiters(for: id) == 0)
    await gate.open()
    await shown.value
    #expect(await gate.cancellations == 1)
    #expect(cache.images[id] == nil)
    #expect(cache.failed.isEmpty)
}

@MainActor @Test func remainingWaiterKeepsDecode() async throws {
    let gate = Gate()
    let cache = gated(gate)
    let id = try AttachmentId("image-a")
    let media = try media()
    cache.retain(only: [id])
    let shown = Task { await cache.load(id, media: media) }
    await gate.waitForEntry()
    let left = Task { await cache.load(id, media: media) }
    await joined(2, cache, id)
    left.cancel()
    #expect(cache.waiters(for: id) == 1)
    await gate.open()
    await shown.value
    await left.value
    #expect(await gate.calls == 1)
    #expect(await gate.cancellations == 0)
    #expect(cache.images[id] != nil)
}

@MainActor @Test func latestFailureDecidesCoverage() async throws {
    let script = Script([true, true, false, false, true])
    let cache = VerifiedImageCache<TestImage> { _ in try await script.next() }
    let first = try AttachmentId("image-a")
    let second = try AttachmentId("image-b")
    let never = try AttachmentId("image-c")
    let media = try media()
    cache.retain(only: [first, second])
    await cache.load(first, media: media)
    await cache.load(second, media: media)
    cache.retain(only: [second])
    #expect(Array(cache.images.keys) == [second])
    #expect(Set(cache.dimensions.keys) == [first, second])
    await cache.load(first, media: media)
    #expect(cache.unverified.isEmpty)
    cache.retain(only: [first])
    await cache.load(first, media: media)
    #expect(cache.unverified == [first])
    await cache.load(first, media: media)
    #expect(cache.failed == [first])
    #expect(cache.images[first] == nil)
    cache.retain(only: [second])
    await cache.load(first, media: media)
    #expect(cache.unverified == [first])
    cache.retain(only: [first])
    await cache.load(first, media: media)
    #expect(cache.images[first] != nil)
    #expect(cache.unverified.isEmpty)
    await cache.load(never, media: media)
    #expect(cache.unverified == [never])
}
