import CryptoKit
import Foundation
@testable import MeatboxCore
import Testing

@Test func leaseThroughSymlinkedRootSurvivesEviction() async throws {
    let (real, alias) = (testDirectory(), testDirectory())
    defer {
        try? FileManager.default.removeItem(at: alias)
        try? FileManager.default.removeItem(at: real)
    }
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let endpoint = try await server.start()
    let (linked, direct) = try (UploadClient(endpoint, root: alias),
                                UploadClient(endpoint, root: real))
    let lease = try linked.leasedBlob("ghijkl")
    await #expect(throws: InboxError.invalidMedia) {
        try await direct.attachments(limit: 10).file(for: direct.media)
    }
    #expect(try Data(contentsOf: lease.url) == Data("ghijkl".utf8))
}

@Test func convertedPlaybackLargerThanBudgetIsRejected() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let store = try client.attachments(limit: 16)
    let grow: @Sendable (URL, URL) async throws -> Void = { _, output in
        try Data(repeating: 1, count: 20).write(to: output)
    }
    await #expect(throws: InboxError.invalidMedia) {
        try await store.playable(client.media, variant: "large", pathExtension: "bin",
                                 make: grow)
    }
    let playback = client.account.directory.appending(path: "playback")
    #expect(try FileManager.default.contentsOfDirectory(atPath: playback.path).isEmpty)
    #expect(try cachedBytes(client.account) <= 16)
}

@Test func refreshRebuildsDamagedPlaybackCopy() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let store = try client.attachments(limit: 64)
    let copy: @Sendable (URL, URL) async throws -> Void = {
        try FileManager.default.copyItem(at: $0, to: $1)
    }
    let damaged = try await store.playable(client.media, variant: "blind", pathExtension: "bin",
                                           make: copy).url
    try Data("abc".utf8).write(to: damaged)
    do {
        let stale = try await store.playable(client.media, variant: "blind",
                                             pathExtension: "bin", make: copy)
        #expect(try Data(contentsOf: stale.url) == Data("abc".utf8))
    }
    let rebuilt = try await store.playable(client.media, variant: "blind", pathExtension: "bin",
                                           refresh: true, make: copy)
    #expect(try Data(contentsOf: rebuilt.url) == Data("abcdef".utf8))
}

@Test func blobInstalledByOneFetchSurvivesAnotherUntilRead() async throws {
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let endpoint = try await server.start()
    let bytes = Data("ghijkl".utf8)
    let digest = try ContentDigest("sha256:" + SHA256.hash(data: bytes).hex)
    let first = PresentMedia(digest: digest, byteSize: MediaCount(milliseconds: 6))
    for _ in 0 ..< 200 {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let client = try UploadClient(endpoint, root: root)
        let key = TransferKey(account: client.account.key, digest: digest, byteSize: 6)
        let partial = AttachmentStore.partialFile(client.account, key)
        try FileManager.default.createDirectory(at: partial.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try bytes.write(to: partial)
        let (one, two) = try (client.attachments(limit: 10), client.attachments(limit: 10))
        let reading = Task { try await one.data(for: first) }
        let (blob, deadline) = (client.account.blob(digest), ContinuousClock.now + .seconds(5))
        while !FileManager.default.fileExists(atPath: blob.path), ContinuousClock.now < deadline {
            await Task.yield()
        }
        let second = Task { try await two.data(for: client.media) }
        #expect(try await reading.value == bytes)
        do {
            #expect(try await second.value == Data("abcdef".utf8))
        } catch InboxError.invalidMedia {}
    }
}

@Test func evictionTotalsBeyondUInt64DoNotTrap() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = try AccountDirectory(root: root, accountId: AccountId("synthetic"))
    let digests = try ["ab", "cd", "ef"].map {
        try ContentDigest("sha256:" + SHA256.hash(data: Data($0.utf8)).hex)
    }
    let blob = account.blob(digests[0])
    try FileManager.default.createDirectory(at: blob.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try Data("ab".utf8).write(to: blob)
    let waiters = try digests.dropFirst().map { digest in
        let key = TransferKey(account: account.key, digest: digest, byteSize: UInt64(Int64.max))
        let partial = AttachmentStore.partialFile(account, key)
        try FileManager.default.createDirectory(at: partial.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data().write(to: partial)
        let waiter = UUID()
        let transfer = Transfer.join(key, waiter: waiter, progress: { _ in }, work: { _ in
            try await Task.sleep(for: .seconds(60))
            throw CancellationError()
        })
        return Task { try await transfer.wait(waiter) }
    }
    do {
        let lease = PlaybackLease(blob)
        #expect(try AttachmentStore.evict(account, limit: .max) == false)
        #expect(FileManager.default.fileExists(atPath: lease.url.path))
    }
    #expect(try AttachmentStore.evict(account, limit: .max))
    #expect(!FileManager.default.fileExists(atPath: blob.path))
    for waiter in waiters {
        waiter.cancel()
        _ = await waiter.result
    }
}

@Test func playbackLeaseKeepsBlobThroughEviction() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let bytes = Data("ghijkl".utf8)
    let digest = try ContentDigest("sha256:" + SHA256.hash(data: bytes).hex)
    let media = PresentMedia(digest: digest, byteSize: MediaCount(milliseconds: 6))
    let blob = client.account.blob(digest)
    try FileManager.default.createDirectory(at: blob.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try bytes.write(to: blob)
    let store = try client.attachments(limit: 64)
    do {
        let lease = try await store.lease(for: media)
        #expect(try AttachmentStore.evict(client.account, limit: 0) == false)
        #expect(FileManager.default.fileExists(atPath: lease.url.path))
    }
    #expect(try AttachmentStore.evict(client.account, limit: 0))
    #expect(!FileManager.default.fileExists(atPath: blob.path))
}

@Test func unreachableFetchKeepsCachedAttachments() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let offline = try #require(URL(string: "http://127.0.0.1:9"))
    let client = try UploadClient(offline, root: root)
    let cached = try client.leasedBlob("ghijkl").url
    await #expect(throws: URLError.self) {
        try await client.attachments(limit: 10).file(for: client.media)
    }
    #expect(try Data(contentsOf: cached) == Data("ghijkl".utf8))
}

@Test func textReadsHoldTheirLeaseUntilDecoded() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let store = try client.attachments(limit: 6)
    let (seen, report) = progressStream()
    #expect(try await store.preview(for: client.media, progress: report)?.text == "abcdef")
    await reach(seen, 6)
}

@Test func textSamplesLoadOnlyABoundedPreview() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try UploadServer()
    defer { withExtendedLifetime(server) {} }
    let client = try await UploadClient(server.start(), root: root)
    let preview = try await client.attachments(limit: 6).preview(for: client.media, byteLimit: 4)
    #expect(preview?.text == "abcd")
    #expect(preview?.truncated == true)
}
