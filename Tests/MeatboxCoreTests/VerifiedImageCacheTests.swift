import Foundation
@testable import MeatboxCore
import Testing

private struct TestImage: OrientedImage {
    let orientedSize: PixelSize
}

private actor Gate {
    private var entered = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?

    func enter() async {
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
        return TestImage(orientedSize: imageSize)
    }
}

private func media() throws -> PresentMedia {
    let digest = try ContentDigest("sha256:" + String(repeating: "c", count: 64))
    let count = try JSONDecoder().decode(MediaCount.self, from: Data("42".utf8))
    return PresentMedia(digest: digest, byteSize: count)
}

private let imageSize = PixelSize(width: 4, height: 3)

@MainActor @Test func latestFailureDecidesCoverage() async throws {
    let script = Script([true, true, false, false, true])
    let cache = VerifiedImageCache<TestImage>(verifier: { _ in imageSize },
                                              loader: { _, _ in try await script.next() })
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

@MainActor @Test func supersededSuccessKeepsNewerFailure() async throws {
    let gate = Gate()
    let cache = VerifiedImageCache<TestImage>(verifier: { _ in
        await gate.enter()
        return imageSize
    }, loader: { _, _ in throw InboxError.invalidMedia })
    let id = try AttachmentId("image-a")
    let media = try media()
    cache.retain(only: [id])
    let verifying = Task { await cache.verify(id, media: media) }
    await gate.waitForEntry()
    await cache.load(id, media: media)
    #expect(cache.failed == [id])
    await gate.open()
    await verifying.value
    #expect(cache.failed == [id])
    #expect(cache.dimensions[id] == nil)
}

@MainActor @Test func rasterizeFailureAfterVerifyMarksFailed() async throws {
    let cache = VerifiedImageCache<TestImage>(verifier: { _ in imageSize },
                                              loader: { _, _ in throw InboxError.invalidMedia })
    let id = try AttachmentId("image-a")
    let media = try media()
    cache.retain(only: [id])
    await cache.verify(id, media: media)
    #expect(cache.dimensions[id] == imageSize)
    #expect(cache.unverified.isEmpty)
    await cache.load(id, media: media)
    #expect(cache.unverified == [id])
    #expect(cache.images[id] == nil)
}

@MainActor @Test func verifyLeavesLiveRasterizeToPublish() async throws {
    for cancelled in [false, true] {
        let gate = Gate()
        let cache = VerifiedImageCache<TestImage>(verifier: { _ in imageSize }, loader: { _, _ in
            await gate.enter()
            try Task.checkCancellation()
            return TestImage(orientedSize: imageSize)
        })
        let id = try AttachmentId("image-a")
        let media = try media()
        cache.retain(only: [id])
        let loading = Task { await cache.load(id, media: media) }
        await gate.waitForEntry()
        let verifying = Task { await cache.verify(id, media: media) }
        await Task.yield()
        #expect(!cache.settled(id))
        if cancelled {
            loading.cancel()
        }
        await gate.open()
        await loading.value
        await verifying.value
        #expect(cache.dimensions[id] == imageSize)
        #expect(cache.failed.isEmpty)
        #expect((cache.images[id] != nil) == !cancelled)
    }
}

private actor LimitLog {
    private(set) var limits: [Int] = []

    func record(_ limit: Int) {
        limits.append(limit)
    }
}

@MainActor @Test func retainedRastersShareOnePixelBudget() async throws {
    let log = LimitLog()
    let cache = VerifiedImageCache<TestImage>(verifier: { _ in imageSize }, loader: { _, limit in
        await log.record(limit)
        return TestImage(orientedSize: imageSize)
    })
    let media = try media()
    let ids = try (0 ..< 40).map { try AttachmentId("image-\($0)") }
    cache.retain(only: [ids[0]])
    await cache.load(ids[0], media: media)
    await cache.load(ids[0], media: media)
    cache.retain(only: Set(ids))
    for id in ids {
        await cache.load(id, media: media)
    }
    let limits = await log.limits
    #expect(limits.count == 41)
    #expect(limits.first == 2048)
    let shared = try #require(limits.last)
    #expect(Set(limits.dropFirst()) == [shared])
    #expect(ids.count * shared * shared * 4 <= 64 << 20)
}
