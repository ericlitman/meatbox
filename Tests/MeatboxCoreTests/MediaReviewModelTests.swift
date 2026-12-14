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
            try context.assert(review.answer(for: spec) == nil)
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
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appending(component: "creator")
    let bytes = Data("media".utf8)
    try bytes.write(to: file)
    let hash = SHA256.hash(data: bytes).hex
    let media = try PresentMedia(digest: ContentDigest("sha256:" + hash),
                                 byteSize: MediaCount(milliseconds: Int64(bytes.count)))
    let suffix = try #require(BlindMetadataSanitizer.fileExtension(for: " Audio/MP4 ; codecs=aac"))
    let url = try BlindMetadataSanitizer.playbackFile(file, media: media, extension: suffix)
    #expect(url.lastPathComponent == hash + ".m4a")
    #expect(try Data(contentsOf: url) == bytes)
    try Data("other".utf8).write(to: file)
    #expect(throws: InboxError.invalidMedia) {
        try BlindMetadataSanitizer.playbackFile(file, media: media, extension: suffix)
    }
}
