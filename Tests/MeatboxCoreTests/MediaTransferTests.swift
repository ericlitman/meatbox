import CryptoKit
import Foundation
@testable import MeatboxCore
import Network
import os
import Testing

@Test func screenshotTransferResumesFromServerOffset() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let result = try await client.transport.uploadScreenshot(client.digest, from: client.store)
    #expect(result.stringValue == "saved")
}

@Test func attachmentStoreResumesPartialMedia() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let store = try client.attachments()
    for partial in ["abc", "abcdefgh"] {
        _ = try client.partial(partial)
        let file = try await store.file(for: client.media)
        #expect(try Data(contentsOf: file) == Data("abcdef".utf8), "\(partial)")
        try FileManager.default.removeItem(at: file)
    }
    #expect(server.ranges.withLock { $0 } == ["bytes=3-", ""])
}

@Test func interruptedDownloadResumesFromReceivedBytes() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer(blob: .interruptedOnce)
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let store = try client.attachments()
    let interrupted = try? await store.file(for: client.media)
    #expect(interrupted == nil)
    let partial = client.account.directory.appending(path: "partial")
        .appending(component: "\(client.digest.stringValue.suffix(64))-6")
    #expect(try Data(contentsOf: partial) == Data("abc".utf8))
    let resumed = try await store.file(for: client.media)
    #expect(try Data(contentsOf: resumed) == Data("abcdef".utf8))
    #expect(server.ranges.withLock { $0 } == ["", "bytes=3-"])
}

@Test func emptyDownloadFailsAfterOneRequest() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer(blob: .empty)
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let store = try client.attachments()
    await #expect(throws: InboxError.invalidMedia) {
        try await store.file(for: client.media)
    }
    #expect(server.ranges.withLock { $0 } == [""])
}

@Test func twoStoresShareOneDownload() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer(blob: .parked)
    defer { withExtendedLifetime(server) {} }
    let endpoint = try await server.start()
    let (first, second) = try (
        UploadClient(endpoint, root: root),
        UploadClient(endpoint, root: root)
    )
    let (stores, media) = try ([first.attachments(), second.attachments()], first.media)
    let (seen, report) = progressStream()
    let (joined, joining) = progressStream()
    async let one = stores[0].file(for: media, progress: report)
    await reach(seen, 3)
    async let two = stores[1].file(for: media, progress: joining)
    await reach(joined, 3)
    server.release()
    for file in try await [one, two] {
        #expect(try Data(contentsOf: file) == Data("abcdef".utf8))
    }
    #expect(server.ranges.withLock { $0 } == [""])
}

@Test func cancellingOnlyWaiterCancelsRequestAndKeepsPartial() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer(blob: .parked)
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let store = try client.attachments()
    let (seen, report) = progressStream()
    let waiter = Task { try await store.file(for: client.media, progress: report) }
    await reach(seen, 3)
    waiter.cancel()
    await #expect(throws: CancellationError.self) { try await waiter.value }
    let deadline = ContinuousClock.now + .seconds(5)
    while server.closed.withLock({ $0 }) == 0, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(server.closed.withLock { $0 } == 1)
    let partial = client.account.directory.appending(path: "partial")
        .appending(component: "\(client.digest.stringValue.suffix(64))-6")
    #expect(try Data(contentsOf: partial) == Data("abc".utf8))
}

@Test func waiterCancelledBeforeJoiningReturnsAtOnce() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer(blob: .parked)
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let store = try client.attachments()
    let waiter = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await store.file(for: client.media)
    }
    let elapsed = await ContinuousClock().measure { _ = await waiter.result }
    #expect(elapsed < .seconds(5))
    await #expect(throws: CancellationError.self) { try await waiter.value }
}

@Test func cancellingOneOfTwoWaitersLetsOtherFinish() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer(blob: .parked)
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let store = try client.attachments()
    let (first, reportFirst) = progressStream()
    let (second, reportSecond) = progressStream()
    let leaving = Task { try await store.file(for: client.media, progress: reportFirst) }
    let staying = Task { try await store.file(for: client.media, progress: reportSecond) }
    await reach(first, 3)
    await reach(second, 3)
    leaving.cancel()
    await #expect(throws: CancellationError.self) { try await leaving.value }
    server.release()
    #expect(try await Data(contentsOf: staying.value) == Data("abcdef".utf8))
    #expect(server.ranges.withLock { $0 } == [""])
}

@Test func declaredSizesUseSeparatePartials() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let store = try client.attachments()
    let wrong = PresentMedia(digest: client.digest, byteSize: MediaCount(milliseconds: 5))
    await #expect(throws: InboxError.invalidMedia) { try await store.file(for: wrong) }
    let file = try await store.file(for: client.media)
    await #expect(throws: InboxError.invalidMedia) { try await store.file(for: wrong) }
    #expect(try Data(contentsOf: file) == Data("abcdef".utf8))
    let partials = try FileManager.default.contentsOfDirectory(
        atPath: client.account.directory.appending(path: "partial").path
    )
    #expect(partials == ["\(client.digest.stringValue.suffix(64))-5"])
    #expect(server.ranges.withLock { $0 } == ["", ""])
}

@Test func fullResponseToRangeRequestRestarts() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer(blob: .ignoresRange)
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    _ = try client.partial("abX")
    let file = try await client.attachments().file(for: client.media)
    #expect(try Data(contentsOf: file) == Data("abcdef".utf8))
    #expect(server.ranges.withLock { $0 } == ["bytes=3-"])
}

@Test func abandonedPartialCountsAgainstBudget() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let stale = try client.partial("abandoned bytes", size: 15)
    try FileManager.default.setAttributes([.modificationDate: Date.distantPast],
                                          ofItemAtPath: stale.path)
    let file = try await client.attachments(limit: 16).file(for: client.media)
    #expect(FileManager.default.fileExists(atPath: file.path))
    #expect(!FileManager.default.fileExists(atPath: stale.path))
}

@Test func interruptedDownloadsStayWithinBudget() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer(blob: .interruptedOnce)
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let stale = try client.partial("stale", size: 5)
    try FileManager.default.setAttributes([.modificationDate: Date.distantPast],
                                          ofItemAtPath: stale.path)
    let interrupted = try? await client.attachments(limit: 7).file(for: client.media)
    #expect(interrupted == nil)
    #expect(!FileManager.default.fileExists(atPath: stale.path))
    #expect(try cachedBytes(client.account) <= 7)
}

@Test func cacheHitWithAlteredBytesIsRefetched() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let store = try client.attachments()
    let blob = client.account.blob(client.digest)
    try FileManager.default.createDirectory(at: blob.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    for stored in ["abcdeX", "abc"] {
        try Data(stored.utf8).write(to: blob)
        let file = try await store.file(for: client.media)
        #expect(try Data(contentsOf: file) == Data("abcdef".utf8), "\(stored)")
    }
    #expect(server.ranges.withLock { $0 } == ["", ""])
}

@Test func downloadThatCannotFitBesideLeasesIsRejected() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let lease = try client.leasedBlob("ghijkl")
    await #expect(throws: InboxError.invalidMedia) {
        try await client.attachments(limit: 10).file(for: client.media)
    }
    #expect(try Data(contentsOf: lease.url) == Data("ghijkl".utf8))
    #expect(!FileManager.default.fileExists(atPath: client.account.blob(client.digest).path))
    #expect(try cachedBytes(client.account) == 6)
    let file = try await client.attachments(limit: 12).file(for: client.media)
    #expect(try Data(contentsOf: file) == Data("abcdef".utf8))
    #expect(try Data(contentsOf: lease.url) == Data("ghijkl".utf8))
}

@Test func installThatCannotFitBesideNewLeaseIsRejected() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer(blob: .parked)
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let store = try client.attachments(limit: 10)
    let (seen, report) = progressStream()
    let fetch = Task { try await store.file(for: client.media, progress: report) }
    await reach(seen, 3)
    let lease = try client.leasedBlob("ghijkl")
    server.release()
    await #expect(throws: InboxError.invalidMedia) { try await fetch.value }
    #expect(try Data(contentsOf: lease.url) == Data("ghijkl".utf8))
    #expect(!FileManager.default.fileExists(atPath: client.account.blob(client.digest).path))
    #expect(try cachedBytes(client.account) <= 10)
}

@Test func slowConsumerPausesBlobStream() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer(blob: .flood)
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let body = try await client.transport.blob(client.digest, from: 0)
    var events = body.events.makeAsyncIterator()
    guard case let .data(first)? = try await events.next() else {
        Issue.record("no data")
        return
    }
    try await Task.sleep(for: .seconds(1))
    #expect(server.sent.withLock { $0 } < UploadServer.floodSize / 2)
    body.flow.consumed(first.count)
    var total = first.count
    try await body.forEachChunk { total += $0.count }
    #expect(total == UploadServer.floodSize)
}

@Test func leasedPlaybackSurvivesEviction() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let store = try client.attachments(limit: 16)
    let copy: @Sendable (URL, URL) async throws -> Void = {
        try FileManager.default.copyItem(at: $0, to: $1)
    }
    var leased: PlaybackLease? = try await store.playable(client.media, variant: "first",
                                                          pathExtension: "bin", make: copy)
    let kept = try #require(leased?.url)
    try FileManager.default.setAttributes([.modificationDate: Date.distantPast],
                                          ofItemAtPath: kept.path)
    _ = try await store.playable(client.media, variant: "second", pathExtension: "bin",
                                 make: copy)
    #expect(try Data(contentsOf: kept) == Data("abcdef".utf8))
    leased = nil
    _ = try await store.playable(client.media, variant: "third", pathExtension: "bin",
                                 make: copy)
    #expect(!FileManager.default.fileExists(atPath: kept.path))
    withExtendedLifetime(leased) {}
}

@Test func screenshotUploadFollowsSignedEndpointMove() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 9, count: 32))
    let endpoint = try await server.start()
    let move = try EndpointMigration(
        accountId: AccountId("synthetic"),
        fromEndpoint: EndpointMigration.normalized(endpoint).absoluteString,
        toEndpoint: endpoint.absoluteString + "/moved",
        issuedAt: Date().ISO8601Format(),
        expiresAt: Date().addingTimeInterval(600).ISO8601Format(),
        seq: 1
    )
    let body = try Data(JSONValue(encoding: move).canonicalJSON().utf8)
    let signature = try key.signature(for: Data("meatbox-endpoint-migration-v1\n".utf8) + body)
    server.moved.withLock { $0 = body.base64URL + "." + signature.base64URL }
    let client = try UploadClient(endpoint, root: root, key: key.publicKey.rawRepresentation)
    let result = try await client.transport.uploadScreenshot(client.digest, from: client.store)
    #expect(result.stringValue == "saved")
    #expect(await client.transport.endpoint.absoluteString == move.toEndpoint)
}

@Test func stoppingTransportCancelsScreenshotUpload() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer(hang: true)
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let upload = Task {
        try await client.transport.uploadScreenshot(client.digest, from: client.store)
    }
    try await Task.sleep(for: .milliseconds(300))
    await client.transport.stop()
    let elapsed = await ContinuousClock().measure { _ = await upload.result }
    #expect(elapsed < .seconds(5))
    #expect(await (try? upload.value) == nil)
}
