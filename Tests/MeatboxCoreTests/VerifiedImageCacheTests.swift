import CryptoKit
import Foundation
@testable import MeatboxCore
import Testing

private struct TestImage: OrientedImage {
    let orientedSize: PixelSize
    var raster = 2048

    func scaled(maxPixelSize: Int) -> Self {
        Self(orientedSize: orientedSize, raster: min(raster, maxPixelSize))
    }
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

    func next(_ limit: Int = 2048) throws -> TestImage {
        guard !outcomes.isEmpty, outcomes.removeFirst() else { throw InboxError.invalidMedia }
        return TestImage(orientedSize: imageSize, raster: limit)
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

@MainActor private func pixels(_ cache: VerifiedImageCache<TestImage>) -> Int {
    cache.images.values.reduce(0) { $0 + $1.raster * $1.raster }
}

private let pixelBudget = 4096 * 4096

@MainActor @Test func retainedRastersShareOnePixelBudget() async throws {
    for flipped in [1, 2] {
        let log = LimitLog()
        let cache = VerifiedImageCache<TestImage>(verifier: { _ in imageSize },
                                                  loader: { _, limit in
                                                      await log.record(limit)
                                                      return TestImage(orientedSize: imageSize,
                                                                       raster: limit)
                                                  })
        let media = try media()
        let ids = try (0 ..< 40).map { try AttachmentId("image-\($0)") }
        cache.retain(only: Set(ids.prefix(flipped)))
        for id in ids.prefix(flipped) {
            await cache.load(id, media: media)
            await cache.load(id, media: media)
        }
        #expect(cache.images.values.map(\.raster) == Array(repeating: 2048, count: flipped))
        cache.retain(only: Set(ids))
        #expect(pixels(cache) <= pixelBudget)
        for id in ids {
            await cache.load(id, media: media)
            #expect(pixels(cache) <= pixelBudget)
        }
        let limits = await log.limits
        #expect(limits.count == 40)
        #expect(Array(limits.prefix(flipped)) == Array(repeating: 2048, count: flipped))
        let shared = try #require(limits.last)
        #expect(Set(limits.dropFirst(flipped)) == [shared])
        #expect(Set(cache.images.values.map(\.raster)) == [shared])
        #expect(ids.count * shared * shared <= pixelBudget)
    }
}

@MainActor @Test func failedUpgradeKeepsWorkingRaster() async throws {
    let script = Script([true, true, true, true, true, false])
    let cache = VerifiedImageCache<TestImage>(verifier: { _ in imageSize },
                                              loader: { _, limit in try await script.next(limit) })
    let media = try media()
    let ids = try (0 ..< 5).map { try AttachmentId("image-\($0)") }
    cache.retain(only: Set(ids))
    for id in ids {
        await cache.load(id, media: media)
    }
    let columns = try #require(cache.images[ids[0]]?.raster)
    #expect(columns < 2048)
    cache.retain(only: [ids[0]])
    await cache.load(ids[0], media: media)
    #expect(cache.images[ids[0]]?.raster == columns)
    #expect(cache.failed.isEmpty)
    #expect(cache.settled(ids[0]))
}

@MainActor @Test func flippingKeepsBaselineAndCoverageWithoutHiddenRasters() async throws {
    let cache = VerifiedImageCache<TestImage>(verifier: { _ in imageSize }, loader: { _, _ in
        TestImage(orientedSize: imageSize)
    })
    let ids = try ["baseline", "a", "b", "c"].map { try AttachmentId($0) }
    let source = try media()
    for key in ids {
        await cache.verify(key, media: source)
    }
    for key in ids.dropFirst() {
        let visible: Set<AttachmentId> = [ids[0], key]
        cache.retain(only: visible)
        for item in visible {
            await cache.load(item, media: source)
        }
        #expect(Set(cache.images.keys) == visible)
        #expect(Set(cache.dimensions.keys) == Set(ids))
        #expect(cache.unverified.isEmpty)
    }
}

@MainActor @Test func fullResolutionLoadsSourcePixels() async throws {
    let log = LimitLog()
    let large = PixelSize(width: 5120, height: 2880)
    let cache = VerifiedImageCache<TestImage>(verifier: { _ in large }, loader: { _, limit in
        await log.record(limit)
        return TestImage(orientedSize: large, raster: min(limit, 5120))
    })
    let id = try AttachmentId("image-a")
    let media = try media()
    cache.retain(only: [id])
    await cache.load(id, media: media)
    #expect(cache.images[id]?.raster == 2048)
    #expect(cache.sourceRasters.isEmpty)
    cache.retain(only: [id], fullResolution: id)
    await cache.load(id, media: media)
    #expect(cache.images[id]?.raster == 5120)
    #expect(cache.sourceRasters == [id])
    await cache.load(id, media: media)
    cache.retain(only: [id])
    #expect(cache.images[id]?.raster == 2048)
    #expect(cache.sourceRasters.isEmpty)
    #expect(await log.limits == [2048, 5120])
}

@MainActor private func area(_ cache: VerifiedImageCache<TestImage>) -> Double {
    cache.images.values.reduce(0) { total, image in
        let size = image.orientedSize
        let scale = Double(image.raster) / max(size.width, size.height)
        return total + size.width * scale * size.height * scale
    }
}

@MainActor @Test func fullResolutionDecodesOnlyTheDisplayedFrameWithinBudget() async throws {
    let log = LimitLog()
    let large = PixelSize(width: 5120, height: 2880)
    let cache = VerifiedImageCache<TestImage>(verifier: { _ in large }, loader: { _, limit in
        await log.record(limit)
        return TestImage(orientedSize: large, raster: min(limit, 5120))
    })
    let ids = try ["baseline", "a", "b"].map { try AttachmentId($0) }
    let media = try media()
    for shown in ids.dropFirst() {
        cache.retain(only: Set(ids), fullResolution: shown)
        for id in ids {
            await cache.load(id, media: media)
            #expect(area(cache) <= Double(pixelBudget))
        }
        #expect(cache.sourceRasters == [shown])
        #expect(cache.images[shown]?.raster == 5120)
        for other in ids where other != shown {
            #expect(try #require(cache.images[other]?.raster) < 2048)
        }
    }
    #expect(await log.limits.filter { $0 == 5120 }.count == 2)
}

@MainActor @Test func oversizedSourceFallsBackToFit() async throws {
    let log = LimitLog()
    let huge = PixelSize(width: 8000, height: 6000)
    let cache = VerifiedImageCache<TestImage>(verifier: { _ in huge }, loader: { _, limit in
        await log.record(limit)
        return TestImage(orientedSize: huge, raster: limit)
    })
    let id = try AttachmentId("image-a")
    cache.retain(only: [id], fullResolution: id)
    try await cache.load(id, media: media())
    #expect(cache.images[id]?.raster == 2048)
    #expect(cache.sourceRasters.isEmpty)
    #expect(cache.fullResolutionUnavailable == [id])
    #expect(cache.failed.isEmpty)
    #expect(await log.limits == [2048])
}

@MainActor @Test func failedFullResolutionKeepsFitRaster() async throws {
    let large = PixelSize(width: 5120, height: 2880)
    let cache = VerifiedImageCache<TestImage>(verifier: { _ in large }, loader: { _, limit in
        guard limit <= 2048 else { throw InboxError.invalidMedia }
        return TestImage(orientedSize: large, raster: limit)
    })
    let id = try AttachmentId("image-a")
    cache.retain(only: [id], fullResolution: id)
    try await cache.load(id, media: media())
    #expect(cache.images[id]?.raster == 2048)
    #expect(cache.sourceRasters.isEmpty)
    #expect(cache.fullResolutionUnavailable == [id])
    #expect(cache.failed.isEmpty)
    cache.retain(only: [id])
    #expect(cache.fullResolutionUnavailable.isEmpty)
}

@Test func fixtureImagesRequireMatchingBytesOnEveryRead() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = try AccountDirectory(root: root, accountId: AccountId("synthetic"))
    let blobs = root.appending(path: "blobs")
    try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
    let store = AttachmentStore(fixturesAt: root.appending(path: "inbox.json"), account: account)
    let bytes = Data(repeating: 1, count: 42)
    let hash = SHA256.hash(data: bytes).hex
    let url = blobs.appending(component: hash)
    let expected = try PresentMedia(digest: ContentDigest("sha256:" + hash),
                                    byteSize: media().byteSize)
    try bytes.write(to: url)
    #expect(try await store.data(for: expected) == bytes)
    try Data(repeating: 2, count: 42).write(to: url)
    await #expect(throws: InboxError.invalidMedia) {
        try await store.data(for: expected)
    }
}
