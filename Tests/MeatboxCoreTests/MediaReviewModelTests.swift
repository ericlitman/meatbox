import AVFoundation
import CryptoKit
import Foundation
@testable import MeatboxCore
import TearPBT
import Testing

private func rates() throws -> RateSpec {
    let specs = try mixedRequests().compactMap { request -> RateSpec? in
        guard case let .rate(spec) = request.interaction else { return nil }
        return spec
    }
    return try #require(specs.first)
}

private struct Offline: DraftTransport {
    func putDraft(_: DraftDocument, expectedVersion _: UInt64) throws -> RemoteDraft {
        throw URLError(.notConnectedToInternet)
    }
}

@Test func peerRatingsForOtherClipsSurviveSave() throws {
    let request = try #require(mixedRequests().first {
        if case .rate = $0.interaction {
            return true
        }
        return false
    })
    guard case let .rate(spec) = request.interaction else { throw InboxError.invalidMedia }
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftFileStore(account: AccountDirectory(root: root,
                                                         accountId: request.authority.recipientId))
    let document = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    let draft = ReviewDraft(document: document, store: store,
                            sync: DraftSyncCoordinator(store: store, transport: Offline()))
    let start = MediaReviewEngine()
    var first = start
    first.rate(spec.items[0], value: spec.scale[0], spec: spec)
    var second = start
    second.rate(spec.items[1], value: spec.scale[1], spec: spec)
    _ = try draft.save(second, from: start)
    let merged = try draft.save(first, from: start)
    let stored = try #require(try draft.latest(MediaReviewEngine.self))
    for review in [merged, stored] {
        #expect(review.verdict(for: spec.items[0]) == .rated(Score(valueId: spec.scale[0].id)))
        #expect(review.verdict(for: spec.items[1]) == .rated(Score(valueId: spec.scale[1].id)))
    }
}

@Test func playbackTransitions() throws {
    let item = try rates().items[0]
    let actions = Gen.array(Gen.int(in: 0 ... 7), minLength: 12, maxLength: 64)
    try checkProperty(actions, seed: 21) { context, commands in
        var review = MediaReviewEngine()
        var state = review.restore(item)
        var playing = false
        var elapsed: Int64 = 0
        var rate: Float = 1
        for command in commands {
            switch command {
            case 0:
                state.play()
                playing = true
            case 1, 2:
                state.pause()
                playing = false
            case 3:
                state.selectRate(1.25)
                rate = 1.25
            case 4, 5:
                state.skip(forward: command == 4)
                elapsed = max(0, elapsed + (command == 4 ? 10000 : -10000))
            case 6:
                let point = try NormalizedPoint(x: 0.2, y: 0.75)
                let anchor = review.capturePlayheadAnchor(for: item, playheadMs: state.playheadMs,
                                                          point: point)
                state.seek(to: elapsed + 378)
                review.addNote("Pause frame", at: anchor)
                let note = review.notes(for: [item]).last
                try context
                    .assert(note?.playheadMs?.value == UInt64(elapsed) && note?.point == point)
                elapsed += 378
            default:
                review.remember(state, for: item)
                state = review.restore(item)
                playing = false
            }
            try context.assert(state.isPlaying == playing && state.selectedRate == rate)
            try context.assert(state.playheadMs == elapsed)
        }
    }
}

@Test func replacedTakesStaySeparate() throws {
    let spec = try rates()
    let item = spec.items[0]
    let replacement = StudyItem(id: item.id, displayLabel: item.displayLabel,
                                attachmentId: item.attachmentId,
                                attachmentDigest: spec.items[1].attachmentDigest)
    let verdicts: [MediaReviewEngine.Verdict] = [
        .rated(Score(valueId: spec.scale[0].id)), .skippedNegative, .broken("Static"), .unrated,
    ]
    try checkProperty(Gen.array(Gen.int(in: 0 ... 3)), seed: 211) { context, actions in
        var review = MediaReviewEngine()
        review.addNote("First", at: review.capturePlayheadAnchor(for: item, playheadMs: 171))
        review.remember(MediaPlaybackState(playheadMs: 272, rate: 1.25), for: item)
        for action in actions {
            review.evaluate(item, as: verdicts[action], spec: spec)
            let data = try JSONEncoder().encode(review)
            review = try JSONDecoder().decode(MediaReviewEngine.self, from: data)
            try context.assert(review.verdict(for: item) == verdicts[action])
            try context.assert(review.changed(replacement))
            try context.assert(review.verdict(for: replacement) == .unrated)
            try context.assert(review.restore(replacement).playheadMs == 0)
            try context.assert(review.notes(for: [replacement]).isEmpty)
            try context.assert(review.restore(item).playheadMs == 272)
        }
        for clip in spec.items {
            review.rate(clip, value: spec.scale[0], spec: spec)
        }
        try context.assert(review.answer(for: spec)?.itemNotes?.count == 1)
    }
}

@Test func neutralCacheFilesVerifyBytes() throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appending(path: "blobs")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appending(component: "creator")
    let bytes = Data("media".utf8)
    try bytes.write(to: file)
    let hash = SHA256.hash(data: bytes).hex
    let media = try PresentMedia(digest: ContentDigest("sha256:" + hash),
                                 byteSize: MediaCount(milliseconds: Int64(bytes.count)))
    let suffix = try #require(BlindMetadataSanitizer.fileExtension(for: " Audio/MP4 ; codecs=aac"))
    let url = try BlindMetadataSanitizer.playbackFile(file, media: media, extension: suffix,
                                                      blind: false)
    #expect(url.pathExtension == "m4a" && url.deletingLastPathComponent().path != folder.path)
    #expect(try Data(contentsOf: url) == bytes)
    try Data("other".utf8).write(to: file)
    #expect(throws: InboxError.invalidMedia) {
        try BlindMetadataSanitizer.playbackFile(file, media: media, extension: suffix,
                                                blind: false)
    }
}

@Test func partialRatingsCompleteWhenEarlyStopAllowed() throws {
    let spec = try rates()
    var review = MediaReviewEngine()
    review.rate(spec.items[0], value: spec.scale[0], spec: spec)
    guard case let .complete(result)? = review.answer(for: spec)?.result else {
        Issue.record("Missing complete ratings")
        return
    }
    #expect(result.ratings.count == 1)
    let strict = RateSpec(sourceRevision: spec.sourceRevision, blind: spec.blind,
                          completion: .all, scale: spec.scale,
                          allowNegativeSkip: spec.allowNegativeSkip,
                          permittedExceptions: spec.permittedExceptions, items: spec.items)
    #expect(review.answer(for: strict) == nil)
}

private func le32(_ value: Int) -> Data {
    withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) }
}

private func be32(_ value: Int) -> Data {
    withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) }
}

private func riff(_ id: String, _ body: Data) -> Data {
    Data(id.utf8) + le32(body.count) + body + (body.count % 2 == 1 ? Data([0]) : Data())
}

private func box(_ type: String, _ body: Data) -> Data {
    be32(body.count + 8) + Data(type.unicodeScalars.map { UInt8($0.value) }) + body
}

private func id3(_ text: String) -> Data {
    let value = Data([3]) + Data(text.utf8)
    let frame = Data("TIT2".utf8) + be32(value.count) + Data([0, 0]) + value
    let size = frame.count
    let syncsafe = [21, 14, 7, 0].map { UInt8((size >> $0) & 0x7F) }
    return Data("ID3".utf8) + Data([3, 0, 0] + syncsafe) + frame
}

private func ape(_ key: String, _ value: String) -> Data {
    let item = le32(value.utf8.count) + le32(0) + Data(key.utf8) + Data([0]) + Data(value.utf8)
    let fields = le32(2000) + le32(item.count + 32) + le32(1)
    return Data("APETAGEX".utf8) + fields + le32(0xA000_0000) + Data(count: 8) + item
        + Data("APETAGEX".utf8) + fields + le32(0x8000_0000) + Data(count: 8)
}

private func flacBlock(_ type: UInt8, _ body: Data, last: Bool = false) -> Data {
    Data([type | (last ? 0x80 : 0)]) + be32(body.count).dropFirst() + body
}

private func iff(_ id: String, _ body: Data) -> Data {
    Data(id.utf8) + be32(body.count) + body + (body.count % 2 == 1 ? Data([0]) : Data())
}

private func samples() -> [String: (bytes: Data, payload: Data)] {
    let pcm = Data(repeating: 7, count: 16000)
    let format = Data([1, 0, 1, 0]) + le32(8000) + le32(16000) + Data([2, 0, 16, 0])
    let info = Data("INFO".utf8) + riff("INAM", Data("Creator Title\0".utf8))
    let wave = Data("WAVE".utf8) + riff("fmt ", format) + riff("LIST", info)
        + riff("id3 ", id3("Creator Tag")) + riff("data", pcm)
    let frame = Data([0xFF, 0xFB, 0x90, 0x64]) + Data(repeating: 0, count: 413)
    let frames = (0 ..< 40).reduce(Data()) { data, _ in data + frame }
    let trailer = Data("TAGCreator V1".utf8) + Data(repeating: 0, count: 115)
    let tagged = box("udta", box("\u{A9}nam", Data("Creator Movie".utf8)))
    let xmp = box("uuid", Data(count: 16) + Data("<x:xmpmeta>Creator Project</x:xmpmeta>".utf8))
    let movie = box("ftyp", Data("M4A ".utf8) + be32(0)) + xmp
        + box("moov", box("mvhd", Data(count: 100)) + tagged + xmp
            + box("trak", box("tkhd", Data(count: 84)) + box("meta", Data("Creator".utf8))))
        + box("mdat", pcm)
    let comment = le32(6) + Data("vendor".utf8) + le32(1) + le32(19)
        + Data("ARTIST=Creator Band".utf8)
    let flac = Data("fLaC".utf8) + flacBlock(0, Data(count: 34)) + flacBlock(3, Data(count: 18))
        + flacBlock(4, comment) + flacBlock(6, Data("Creator Cover".utf8))
        + flacBlock(1, Data(count: 16), last: true) + pcm
    let common = iff("COMM", Data(count: 18))
    let sound = iff("SSND", Data(count: 8) + pcm)
    let chunks = common + iff("NAME", Data("Creator Song".utf8)) + iff("AUTH", Data("Creator".utf8))
        + iff("ANNO", Data("Creator note".utf8)) + sound
    let aiff = Data("FORM".utf8) + be32(chunks.count + 4) + Data("AIFF".utf8) + chunks
    return ["wav": (Data("RIFF".utf8) + le32(wave.count) + wave, pcm),
            "mp3": (id3("Creator Tag") + frames + ape("Artist", "Creator Producer") + trailer,
                    frames),
            "aac": (frames + ape("Artist", "Creator Producer"), frames), "m4a": (movie, pcm),
            "flac": (flac, Data("fLaC".utf8) + flacBlock(0, Data(count: 34))
                + flacBlock(3, Data(count: 18), last: true) + pcm),
            "aiff": (aiff, Data("FORM".utf8) + be32(common.count + sound.count + 4)
                + Data("AIFF".utf8) + common + sound)]
}

@Test func blindPlaybackCopiesDropEmbeddedTags() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appending(path: "blobs")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for (suffix, sample) in samples() {
        let file = folder.appending(component: suffix)
        try sample.bytes.write(to: file)
        let media = try PresentMedia(
            digest: ContentDigest("sha256:" + SHA256.hash(data: sample.bytes).hex),
            byteSize: MediaCount(milliseconds: Int64(sample.bytes.count))
        )
        let url = try BlindMetadataSanitizer.playbackFile(file, media: media, extension: suffix,
                                                          blind: true)
        let copy = try Data(contentsOf: url)
        #expect(copy.range(of: Data("Creator".utf8)) == nil, "\(suffix)")
        #expect(copy.range(of: sample.payload) != nil, "\(suffix)")
        if ["flac", "aiff"].contains(suffix) {
            #expect(copy == sample.payload, "\(suffix)")
        }
        if ["wav", "mp3"].contains(suffix) {
            for tag in try await AVURLAsset(url: url).load(.metadata) {
                let value = try await tag.load(.stringValue) ?? ""
                #expect(!value.contains("Creator"), "\(suffix) \(tag)")
            }
        }
    }
}

@Test func nestedMovieBoxesFailWithoutDeepRecursion() throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appending(path: "blobs")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let depth = 200_000
    let inner = box("mdat", Data(count: 8))
    var bytes = Data(capacity: depth * 8 + inner.count)
    for level in 0 ..< depth {
        bytes += be32((depth - level) * 8 + inner.count) + Data("moov".utf8)
    }
    bytes += inner
    let file = folder.appending(component: "nested")
    try bytes.write(to: file)
    let media = try PresentMedia(digest: ContentDigest("sha256:" + SHA256.hash(data: bytes).hex),
                                 byteSize: MediaCount(milliseconds: Int64(bytes.count)))
    #expect(throws: InboxError.invalidMedia) {
        try BlindMetadataSanitizer.playbackFile(file, media: media, extension: "mp4", blind: true)
    }
}
