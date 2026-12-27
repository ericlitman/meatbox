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

private func rateRequest() throws -> DecisionRequest {
    try #require(mixedRequests().first {
        if case .rate = $0.interaction {
            return true
        }
        return false
    })
}

private func blank() throws -> DraftDocument {
    let request = try rateRequest()
    return DraftDocument(request: request, updatedAt: request.revision.updatedAt)
}

@MainActor @Test func peerRatingsForOtherClipsSurviveSave() throws {
    let request = try rateRequest()
    guard case let .rate(spec) = request.interaction else { throw InboxError.invalidMedia }
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftFileStore(account: AccountDirectory(root: root,
                                                         accountId: request.authority.recipientId))
    let sync = DraftSyncCoordinator(store: store, transport: Offline())
    let first = try DraftSession(request: request, store: store, sync: sync)
    let second = try DraftSession(request: request, store: store, sync: sync)
    second.update { document in
        var review = MediaReviewEngine(spec: spec, document: document)
        review.rate(spec.items[1], value: spec.scale[1])
        document = review.document
    }
    first.update { document in
        var review = MediaReviewEngine(spec: spec, document: document)
        review.rate(spec.items[0], value: spec.scale[0])
        document = review.document
    }
    let stored = try #require(try store.load(request.identity.requestId,
                                             revision: request.revision.revision))
    for document in [first.document, stored.draft] {
        let review = MediaReviewEngine(spec: spec, document: document)
        #expect(review.verdict(for: spec.items[0]) == .rated(Score(valueId: spec.scale[0].id)))
        #expect(review.verdict(for: spec.items[1]) == .rated(Score(valueId: spec.scale[1].id)))
    }
}

@Test func playbackTransitions() throws {
    let item = try rates().items[0]
    let actions = Gen.array(Gen.int(in: 0 ... 7), minLength: 12, maxLength: 64)
    let start = try blank()
    try checkProperty(actions, seed: 21) { context, commands in
        var document = start
        var state = MediaPlaybackState(playheadMs: document.playheadMs(for: item))
        var playing = false
        var elapsed: Int64 = 0
        var rate: Float = 1
        var moved = false
        for command in commands {
            switch command {
            case 0:
                state.play()
                playing = true
                moved = true
            case 1, 2:
                state.pause()
                playing = false
            case 3:
                state.selectRate(1.25)
                rate = 1.25
            case 4, 5:
                state.skip(forward: command == 4)
                elapsed = max(0, elapsed + (command == 4 ? 10000 : -10000))
                moved = true
            case 6:
                let point = try NormalizedPoint(x: 0.2, y: 0.75)
                let anchor = PlayheadAnchor(item: item, playheadMs: state.playheadMs, point: point)
                state.seek(to: elapsed + 378)
                document.addNote("Pause frame", at: anchor)
                let note = document.notes(for: [item]).last
                try context
                    .assert(note?.playheadMs?.value == UInt64(elapsed) && note?.point == point)
                elapsed += 378
            default:
                document.remember(playheadMs: state.playheadMs, for: item)
                state = MediaPlaybackState(playheadMs: document.playheadMs(for: item), rate: rate)
                playing = false
                moved = false
            }
            try context.assert(state.isPlaying == playing && state.selectedRate == rate)
            try context.assert(state.playheadMs == elapsed && state.moved == moved)
        }
    }
}

@Test func onlyScrubbingMovesTheRestoredPlayhead() {
    var state = MediaPlaybackState(playheadMs: 4000)
    state.seek(to: 9000)
    #expect(!state.moved)
    state.scrub(to: 2000)
    #expect(state.moved && state.playheadMs == 2000)
}

@Test func savedPausedPlayheadNeedsNewMovementBeforeSavingAgain() {
    var state = MediaPlaybackState(playheadMs: 0)
    state.play()
    state.seek(to: 10000)
    state.saved()
    #expect(state.moved)
    state.pause()
    state.saved()
    #expect(!state.moved)
    state.scrub(to: 12000)
    #expect(state.moved)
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
    let start = try blank()
    try checkProperty(Gen.array(Gen.int(in: 0 ... 3)), seed: 211) { context, actions in
        var document = start
        document.addNote("First", at: PlayheadAnchor(item: item, playheadMs: 171))
        document.remember(playheadMs: 272, for: item)
        var review = MediaReviewEngine(spec: spec, document: document)
        for action in actions {
            review.evaluate(item, as: verdicts[action])
            let data = try JSONEncoder().encode(review.document)
            review = try MediaReviewEngine(spec: spec, document: JSONDecoder()
                .decode(DraftDocument.self, from: data))
            try context.assert(review.verdict(for: item) == verdicts[action])
            try context.assert(review.verdict(for: replacement) == .unrated)
            try context.assert(review.document.playheadMs(for: replacement) == 0)
            try context.assert(review.document.notes(for: [replacement]).isEmpty)
            try context.assert(review.document.playheadMs(for: item) == 272)
        }
        for clip in spec.items {
            review.rate(clip, value: spec.scale[0])
        }
        try context.assert(review.answer()?.itemNotes?.count == 1)
    }
}

@Test func partialRatingsCompleteWhenEarlyStopAllowed() throws {
    let spec = try rates()
    var review = try MediaReviewEngine(spec: spec, document: blank())
    review.rate(spec.items[0], value: spec.scale[0])
    guard case let .complete(result)? = review.answer()?.result else {
        Issue.record("Missing complete ratings")
        return
    }
    #expect(result.ratings.count == 1)
    let strict = RateSpec(sourceRevision: spec.sourceRevision, blind: spec.blind,
                          completion: .all, scale: spec.scale,
                          allowNegativeSkip: spec.allowNegativeSkip,
                          permittedExceptions: spec.permittedExceptions, items: spec.items)
    #expect(MediaReviewEngine(spec: strict, document: review.document).answer() == nil)
}

private func revoking(_ request: DecisionRequest, _ safe: [Bool]) throws -> DecisionRequest {
    let data = try JSONEncoder().encode(request)
    var root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    var evidence = try #require(root["evidence"] as? [String: Any])
    var attachments = try #require(evidence["attachments"] as? [[String: Any]])
    attachments[0]["transcriptAttachmentId"] = attachments[1]["id"]
    for (index, value) in safe.enumerated() {
        attachments[index]["blindSafe"] = value
    }
    evidence["attachments"] = attachments
    root["evidence"] = evidence
    return try JSONDecoder().decode(DecisionRequest.self,
                                    from: JSONSerialization.data(withJSONObject: root))
}

@Test func revokingBlindSafetyRemovesSample() throws {
    let request = try #require(mixedRequests().first {
        if case let .rank(spec) = $0.interaction {
            return spec.blind
        }
        return false
    })
    let source = request.evidence.attachments[0]
    guard case let .present(media) = source.availability else { throw InboxError.invalidMedia }
    let item = StudyItem(id: "clip", displayLabel: "Creator", attachmentId: source.id,
                         attachmentDigest: media.digest)
    let both = try revoking(request, [true, true]).sample(for: item)
    #expect(both?.media == media && both?.transcript != nil && both?.blind == true)
    let script = try revoking(request, [true, false]).sample(for: item)
    #expect(script != nil && script?.transcript == nil)
    #expect(try revoking(request, [false, true]).sample(for: item) == nil)
}

@Test func privateNoteNeverBecomesEarlyRatingFeedback() throws {
    var document = try blank()
    document.generalNote = "private"
    var review = try MediaReviewEngine(spec: rates(), document: document)
    #expect(review.feedback.isEmpty)
    review.setFeedback("shared")
    #expect(review.feedback == "shared" && review.document.generalNote == "private")
}

@Test func briefMetadataKeepsAudioPlayback() throws {
    let request = try rateRequest()
    var items = try request.evidence.attachments.map(JSONValue.init(encoding:))
    guard case var .object(clip) = items[0] else { throw ContractError.invalid("clip") }
    clip["webBrief"] = .object(["desktopPreferred": .bool(false), "allowedFocusIds": .array([])])
    items[0] = .object(clip)
    let tagged = try altered(request, field: "evidence", key: "attachments", value: .array(items))
    let source = tagged.evidence.attachments[0]
    guard case let .present(media) = source.availability else { throw InboxError.invalidMedia }
    let item = StudyItem(id: "clip", displayLabel: "Clip", attachmentId: source.id,
                         attachmentDigest: media.digest)
    #expect(source.webBrief != nil && tagged.sample(for: item)?.presentation == .playback)
}

private struct VideoShape {
    let width: Double
    let height: Double
    var transform = CGAffineTransform.identity
    var expected = 16.0 / 9
}

private let videoShapes: [VideoShape] = {
    let tall = 602.0 / 1280
    let quarter = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 602, ty: 0)
    let threeQuarters = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 1280)
    let half = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 602, ty: 1280)
    let mirrored = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 602, ty: 0)
    return [
        VideoShape(width: 602, height: 1280, expected: tall),
        VideoShape(width: 1280, height: 720),
        VideoShape(width: 1280, height: 602, transform: quarter, expected: tall),
        VideoShape(width: 1280, height: 602, transform: threeQuarters, expected: tall),
        VideoShape(width: 602, height: 1280, transform: half, expected: tall),
        VideoShape(width: 602, height: 1280, transform: mirrored, expected: tall),
        VideoShape(width: 100, height: 100, transform: .init(scaleX: 2, y: 1), expected: 2),
        VideoShape(width: 0, height: 720),
        VideoShape(width: 1000, height: 0),
        VideoShape(width: -1000, height: 720),
        VideoShape(width: 1000, height: -720),
        VideoShape(width: .nan, height: 720),
        VideoShape(width: .infinity, height: 720),
        VideoShape(width: 1000, height: .infinity),
        VideoShape(width: 1000, height: 720, transform: .init(scaleX: 0, y: 0)),
        VideoShape(width: 1000, height: 720, transform: .init(scaleX: .nan, y: 1)),
    ]
}()

@Test(arguments: videoShapes)
private func videoShape(_ shape: VideoShape) {
    let size = CGSize(width: shape.width, height: shape.height)
    let ratio = VideoGeometry.aspectRatio(naturalSize: size, preferredTransform: shape.transform)
    #expect(abs(ratio - shape.expected) < 1e-9)
}
