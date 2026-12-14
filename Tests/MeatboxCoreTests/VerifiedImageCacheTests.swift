import Foundation
@testable import MeatboxCore
import Testing

private struct TestImage: OrientedImage {
    let orientedSize: PixelSize
}

private actor Gate {
    private(set) var calls = 0
    private var entered = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?

    func enter() async {
        calls += 1
        entered = true
        arrival?.resume()
        arrival = nil
        await withCheckedContinuation { release = $0 }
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
        return TestImage(orientedSize: PixelSize(width: 4, height: 3))
    }
}

private func media() throws -> PresentMedia {
    let digest = try ContentDigest("sha256:" + String(repeating: "c", count: 64))
    let count = try JSONDecoder().decode(MediaCount.self, from: Data("42".utf8))
    return PresentMedia(digest: digest, byteSize: count)
}

@MainActor @Test func concurrentLoadsShareOneDecode() async throws {
    let gate = Gate()
    let cache = VerifiedImageCache<TestImage> { _ in
        await gate.enter()
        return TestImage(orientedSize: PixelSize(width: 4, height: 3))
    }
    let id = try AttachmentId("image-a")
    let media = try media()
    let shown = Task { await cache.load(id, media: media, retaining: true) }
    let checked = Task { await cache.load(id, media: media, retaining: false) }
    await gate.waitForEntry()
    await gate.open()
    await shown.value
    await checked.value
    #expect(await gate.calls == 1)
    #expect(cache.images[id] != nil)
    #expect(cache.failed.isEmpty)
}

@MainActor @Test func evictedRastersKeepVerifiedCoverage() async throws {
    let script = Script([true, true])
    let cache = VerifiedImageCache<TestImage> { _ in try await script.next() }
    let first = try AttachmentId("image-a")
    let second = try AttachmentId("image-b")
    let never = try AttachmentId("image-c")
    let media = try media()
    await cache.load(first, media: media, retaining: true)
    await cache.load(second, media: media, retaining: true)
    cache.retain(only: [second])
    #expect(Array(cache.images.keys) == [second])
    #expect(Set(cache.dimensions.keys) == [first, second])
    await cache.load(first, media: media, retaining: false)
    #expect(cache.failed.isEmpty)
    await cache.load(first, media: media, retaining: true)
    #expect(cache.failed == [first])
    #expect(cache.unverified.isEmpty)
    #expect(cache.images[second] != nil)
    await cache.load(never, media: media, retaining: false)
    #expect(cache.unverified == [never])
}
