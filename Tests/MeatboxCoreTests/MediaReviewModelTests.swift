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
    let movie = box("ftyp", Data("M4A ".utf8) + be32(0)) + box("moov", box("mvhd", Data(count: 100))
        + tagged + box("trak", box("tkhd", Data(count: 84)) + box("meta", Data("Creator".utf8))))
        + box("mdat", pcm)
    return ["wav": (Data("RIFF".utf8) + le32(wave.count) + wave, pcm),
            "mp3": (id3("Creator Tag") + frames + trailer, frames), "m4a": (movie, pcm)]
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
        if suffix != "m4a" {
            for tag in try await AVURLAsset(url: url).load(.metadata) {
                let value = try await tag.load(.stringValue) ?? ""
                #expect(!value.contains("Creator"), "\(suffix) \(tag)")
            }
        }
    }
}
