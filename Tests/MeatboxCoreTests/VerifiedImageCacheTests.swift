import Foundation
@testable import MeatboxCore
import os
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

@MainActor @Test func supersededSuccessKeepsNewerFailure() async throws {
    let gate = Gate()
    let cache = VerifiedImageCache<TestImage>(verifier: { _ in
        await gate.enter()
        return imageSize
    }, loader: { _ in throw InboxError.invalidMedia })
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
                                              loader: { _ in throw InboxError.invalidMedia })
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
        let cache = VerifiedImageCache<TestImage>(verifier: { _ in imageSize }, loader: { _ in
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

private actor Turnstile {
    private var arrivals = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var watcher: (count: Int, continuation: CheckedContinuation<Void, Never>)?

    func pass() async {
        arrivals += 1
        if let watcher, arrivals >= watcher.count {
            watcher.continuation.resume()
            self.watcher = nil
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func waitFor(_ count: Int) async {
        guard arrivals < count else { return }
        await withCheckedContinuation { watcher = (count, $0) }
    }

    func open() {
        for continuation in waiting {
            continuation.resume()
        }
        waiting.removeAll()
    }
}

@Test func rasterizerDecodesOneImageAtATime() async throws {
    let rasterizer = Rasterizer()
    let turnstile = Turnstile()
    let activity = OSAllocatedUnfairLock(initialState: (active: 0, peak: 0, decodes: 0))
    let requests = (0 ..< 8).map { _ in
        Task {
            try await rasterizer.rasterize {
                await turnstile.pass()
                return Data()
            } decode: { _ in
                activity.withLock { state in
                    state.active += 1
                    state.peak = max(state.peak, state.active)
                    state.decodes += 1
                }
                usleep(2000)
                activity.withLock { $0.active -= 1 }
            }
        }
    }
    await turnstile.waitFor(requests.count)
    for request in requests.indices where request % 2 == 1 {
        requests[request].cancel()
    }
    await turnstile.open()
    var cancellations = 0
    for request in requests {
        do {
            try await request.value
        } catch is CancellationError {
            cancellations += 1
        }
    }
    #expect(cancellations == 4)
    #expect(activity.withLock { $0.peak } == 1)
    #expect(activity.withLock { $0.decodes } == 4)
}
