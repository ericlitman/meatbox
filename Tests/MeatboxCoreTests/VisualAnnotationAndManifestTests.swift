import Foundation
@testable import MeatboxCore
import TearPBT
import Testing

func image(
    _ id: String, hash: String = "a", missing: Bool = false, type: String = "image/png"
) throws -> MeatboxCore.Attachment {
    let digest = try ContentDigest("sha256:" + String(repeating: hash, count: 64))
    let count = try JSONDecoder().decode(MediaCount.self, from: Data("42".utf8))
    let present = PresentMedia(digest: digest, byteSize: count)
    return try MeatboxCore.Attachment(id: AttachmentId(id), mediaType: type, label: nil,
                                      accessibleDescription: id, asOf: nil, widthPx: 100,
                                      heightPx: 100,
                                      durationMs: nil, blindSafe: false,
                                      availability: missing ? .missing(.init(reason: "Absent"))
                                          : .present(present))
}

func choice(_ id: String, _ ids: [AttachmentId], approval: Bool = false) -> Choice {
    Choice(id: id, label: id, effect: id, attachmentIds: ids, nonBindingEstimate: nil,
           requiresFullCoverage: approval)
}

func spec(
    _ choices: [Choice], pairs: [ComparisonPair]? = nil, custom: Bool = false,
    scopes: [String] = ["cover"]
) -> ChoiceSpec {
    ChoiceSpec(choices: choices, allowCustomResponse: custom, optionalScopes: scopes,
               recommendedChoiceId: nil, wrapUpChoiceId: nil,
               comparisonManifest: pairs.map { ComparisonManifest(pairs: $0) })
}

private func baseRequest() throws -> DecisionRequest {
    let rows = try fixture("choice-direction-with-price.json", as: [FixtureRow].self)
    guard case let .supported(base) = rows[0].request else { throw ContractError.invalid("base") }
    return base
}

func request(
    _ options: ChoiceSpec, _ evidence: Evidence, revision: UInt32? = nil, account: String? = nil,
    features: [String] = [], expiresAt: Timestamp? = nil, state: RequestState? = nil
) throws -> DecisionRequest {
    let base = try baseRequest()
    let current = base.revision
    let authority = try account.map {
        try Authority(recipientId: AccountId($0), publisherId: base.authority.publisherId,
                      kind: base.authority.kind,
                      explicitProjectConfirmed: base.authority.explicitProjectConfirmed)
    } ?? base.authority
    return DecisionRequest(
        schemaVersion: 1, requiredFeatures: features, identity: base.identity,
        revision: Revision(revision: revision ?? current.revision, state: state ?? current.state,
                           receivedAt: current.receivedAt, updatedAt: current.updatedAt,
                           expiresAt: expiresAt ?? current.expiresAt,
                           contentDigest: current.contentDigest,
                           changeSummary: nil, invalidatedIds: nil),
        presentation: base.presentation, evidence: evidence, authority: authority,
        returnRoute: base.returnRoute, interaction: .choice(options),
        clarifications: [], outcome: nil
    )
}

func annotations(
    _ options: ChoiceSpec, _ evidence: Evidence
) throws -> VisualAnnotationStore {
    try #require(VisualAnnotationStore(request: request(options, evidence)))
}

@Test(arguments: [0, 1, 2, 3, 4, 5, 6, 7, 8])
func comparisonManifestFilterTable(caseID: Int) throws {
    let count = switch caseID {
    case 0: 0
    case 4: 4
    default: 2
    }
    let exceptionIndices: Set<Int> = switch caseID {
    case 2, 5: Set(0 ..< count)
    case 6, 8: [0]
    default: []
    }
    let missingIndices: Set<Int> = switch caseID {
    case 3: [0]
    case 7: [0]
    case 8: [1]
    default: []
    }
    var attachments: [MeatboxCore.Attachment] = []
    let pairs = try (0 ..< count).map { index in
        let before = try image("filter-before-\(index)", missing: missingIndices.contains(index))
        let after = try image("filter-after-\(index)", missing: missingIndices.contains(index))
        attachments += [before, after]
        return ComparisonPair(id: "filter-\(index)", name: "Pair \(index)",
                              beforeAttachmentId: before.id, afterAttachmentId: after.id,
                              isException: exceptionIndices.contains(index), exceptionSummary: nil)
    }
    let store = try annotations(
        spec([choice("approve", [])], pairs: pairs),
        Evidence(declaredItemCount: UInt32(count), attachments: attachments)
    )
    let manifest = try #require(store.manifest)
    let expectedFilter = [false, false, false, true, false, false, true, true, false][caseID]
    #expect(manifest.showsExceptionsFilter == expectedFilter)
    let expectedVisible = switch caseID {
    case 3, 6: ["filter-0"]
    case 7: ["filter-0"]
    case 8: pairs.map(\.id)
    default: pairs.map(\.id)
    }
    #expect(manifest.visiblePairs.map(\.id) == expectedVisible)
}

private func validate(_ store: VisualAnnotationStore, answer: ChoiceAnswer) throws {
    let base = try baseRequest()
    let request = DecisionRequest(
        schemaVersion: 1, requiredFeatures: [], identity: base.identity, revision: base.revision,
        presentation: base.presentation, evidence: store.evidence, authority: base.authority,
        returnRoute: base.returnRoute, interaction: .choice(store.spec),
        clarifications: [], outcome: nil
    )
    let submission = try AnswerSubmission(
        requestId: base.identity.requestId, baseRevision: base.revision.revision,
        idempotencyKey: IdempotencyKey("comparison"), answer: .choice(answer)
    )
    let bytes = try JSONEncoder().encode(submission)
    let decoded = try JSONDecoder().decode(AnswerSubmission.self, from: bytes)
    let now = try Timestamp("2026-06-11T12:00:00Z")
    #expect(decoded == submission)
    #expect(ContractCompatibility.validateAnswerPreFlight(
        request: request, submission: decoded, now: now
    ).isEmpty)
}

@Test func inspectingAndAnnotatingNeverVoteOrRaiseKeyboard() throws {
    let first = try image("image-a")
    let second = try image("image-b")
    let evidence = Evidence(declaredItemCount: 2, attachments: [first, second])
    let options = spec([choice("a", [first.id]), choice("b", [second.id])])
    var store = try annotations(options, evidence)
    let source = try #require(store.source(candidateId: "b", attachmentId: second.id))
    store.inspect("b")
    #expect(store.viewedCandidateId == "b")
    #expect(store.scopes.isEmpty)
    let point = try NormalizedPoint(x: 0.2, y: 0.4)
    store.placePin(on: source, at: point)
    #expect(store.editor == nil)
    store.beginNoteEdit(for: .pin(1))
    #expect(store.editor == .pin(1))
    store.setNote("Roofline")
    let moved = try NormalizedPoint(x: 0.6, y: 0.3)
    store.movePin(1, to: moved)
    #expect(store.editor == nil)
    store.placePin(on: source, at: point)
    store.beginNoteEdit(for: .pin(2))
    store.removePin(2)
    #expect(store.editor == nil)
    store.beginNoteEdit(for: .candidate(source))
    store.setNote("Keep the trim")
    #expect(store.selectedChoiceId == nil)
    #expect(store.answer() == nil)
    store.select("a")
    store.inspect("b")
    store.setScope("cover", enabled: true)
    store.setScope("everything", enabled: true)
    let answer = try #require(store.answer())
    #expect(answer.selectedChoiceId == "a")
    #expect(answer.scopes == ["cover"])
    #expect(answer.pins?.first?.point == moved)
    #expect(answer.pins?.first?.note == "Roofline")
    #expect(answer.candidateNotes?.first?.candidateId == "b")
    var removed = store
    removed.removeCandidateNote(for: source)
    #expect(removed.answer()?.candidateNotes == nil && removed.answer()?.pins == answer.pins)
    try validate(store, answer: answer)
    let replacement = try image("image-b", hash: "b")
    try store.revise(request(options, Evidence(declaredItemCount: 2,
                                               attachments: [first, replacement])))
    #expect(try store.isStale(#require(store.pins.first)))
    #expect(try store.isStale(#require(store.candidateNotes.first)))
    #expect(store.scopes.isEmpty)
    store.select("b")
    let updated = try #require(store.answer())
    #expect(updated.pins == nil)
    #expect(updated.candidateNotes == nil)
}

func manifestReview(
    count: Int = 23, missing: String? = nil, declared: UInt32 = 23
) throws -> VisualAnnotationStore {
    var attachments = [MeatboxCore.Attachment]()
    let pairs = try (1 ... count).map { index in
        let before = try image("before-\(index)", missing: missing == "before-\(index)")
        let after = try image("after-\(index)", missing: missing == "after-\(index)")
        attachments += [before, after]
        return ComparisonPair(id: "\(index)", name: "Pair \(index)",
                              beforeAttachmentId: before.id, afterAttachmentId: after.id,
                              isException: index == 3, exceptionSummary: nil)
    }
    let options = spec([choice("approve", [], approval: true), choice("changes", [])],
                       pairs: pairs)
    return try annotations(options, Evidence(declaredItemCount: declared, attachments: attachments))
}

@Test func manifestStartsWithExceptionsAndGuardsEveryApproval() throws {
    var clean = try manifestReview(count: 2, declared: 2)
    #expect(clean.manifest?.visiblePairs.map(\.id) == ["1", "2"])
    try clean.manifest?.setUnavailable([AttachmentId("before-2")])
    #expect(clean.manifest?.visiblePairs.map(\.id) == ["2"])
    var store = try manifestReview()
    #expect(store.manifest?.coverageStatus == .complete)
    #expect(store.manifest?.visiblePairs.map(\.id) == ["3"])
    store.manifest?.showingAll = true
    #expect(store.manifest?.visiblePairs.count == 23)
    store.manifest?.toggleFlag("23")
    store.manifest?.toggleFlag("24")
    store.select("approve")
    let answer = try #require(store.answer())
    #expect(answer.flaggedPairIds == ["23"])
    try validate(store, answer: answer)
    try store.manifest?.setUnavailable([AttachmentId("before-9")])
    #expect(store.answer() == nil)
    var missing = try manifestReview(missing: "before-14")
    #expect(missing.manifest?.visiblePairs.map(\.id) == ["3", "14"])
    #expect(missing.manifest?.coverageStatus == .incomplete(missingPairIds: ["14"]))
    missing.select("approve")
    #expect(missing.answer() == nil)
    missing.select("changes")
    try validate(missing, answer: #require(missing.answer()))
}

@Test func anyMissingSideOrCountMismatchBlocksApproval() throws {
    try checkProperty(Gen.int(in: 1 ... 50)) { context, count in
        for side in ["before", "after"] {
            let store = try manifestReview(
                count: count,
                missing: "\(side)-\(count)",
                declared: UInt32(count)
            )
            try context.assert(!store.canSelect("approve"))
            try context.assert(store.manifest?.visiblePairs.last?.id == "\(count)")
        }
        let mismatch = try manifestReview(count: count, declared: UInt32(count + 1))
        try context.assert(!mismatch.canSelect("approve"))
    }
}

@Test func sixAfterImagesPermitOnlyDirection() throws {
    let images = try (1 ... 6).map { try image("after-\($0)") }
    let evidence = Evidence(declaredItemCount: 6, attachments: images)
    let directions = images.map { choice($0.id.stringValue, [$0.id]) }
    var store = try annotations(spec(directions), evidence)
    store.select("after-2")
    try validate(store, answer: #require(store.answer()))
    let pairs = images.map {
        ComparisonPair(id: $0.id.stringValue, name: $0.id.stringValue, beforeAttachmentId: nil,
                       afterAttachmentId: $0.id, isException: false, exceptionSummary: nil)
    }
    let approval = choice("approve", images.map(\.id), approval: true)
    for options in [spec([approval]), spec([approval], pairs: pairs)] {
        let attempt = try annotations(options, evidence)
        #expect(!attempt.canSelect("approve"))
    }
}

@Test func comparisonDisclosesExactScaledAndMismatchedSources() {
    typealias Item = ComparisonAlignmentAnalyzer.Item
    let first = Item(label: "Before", widthPx: 800, heightPx: 400)
    let scaled = Item(label: "After", widthPx: 1600, heightPx: 800)
    let crop = Item(label: "Crop", widthPx: 1600, heightPx: 799)
    #expect(ComparisonAlignmentAnalyzer.analyze([first, first]) == .exactMatch)
    #expect(ComparisonAlignmentAnalyzer.analyze([first, scaled]) == .scaledSameAspect)
    #expect(ComparisonAlignmentAnalyzer.analyze([first, crop])
        == .mismatchedDimensions(details: [first, crop]))
}

@Test func allowedCustomResponseSendsWithoutAChoice() throws {
    let first = try image("image-a")
    let evidence = Evidence(declaredItemCount: 1, attachments: [first])
    let options = [choice("a", [first.id])]
    var store = try annotations(spec(options, custom: true), evidence)
    #expect(store.answer(replyText: "  ") == nil)
    let answer = try #require(store.answer(replyText: "Something warmer"))
    #expect(answer.selectedChoiceId == nil)
    #expect(answer.customResponse == "Something warmer")
    try validate(store, answer: answer)
    store.select("a")
    let selected = try #require(store.answer(replyText: "Something warmer"))
    #expect(selected.customResponse == nil)
    #expect(selected.note == "Something warmer")
    #expect(selected.selectedChoiceId == "a")
    store.restore(VisualDraft(selectedChoiceId: nil, customResponse: "keep legacy", scopes: [],
                              pins: [], candidateNotes: [], flaggedPairIds: []))
    store.select("a")
    let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(store.draft))
    #expect((encoded as? [String: Any])?["customResponse"] as? String == "")
    let closed = try annotations(spec(options), evidence)
    #expect(closed.answer(replyText: "Neither") == nil)
}

@Test func choiceScopeAndPairIdsCompareUTF8Bytes() throws {
    let composed = "\u{E9}"
    let decomposed = "e\u{301}"
    #expect(composed == decomposed)
    let first = try image("image-a")
    let second = try image("image-b")
    let pairs = [composed, decomposed].map {
        ComparisonPair(id: $0, name: $0, beforeAttachmentId: first.id,
                       afterAttachmentId: second.id, isException: true, exceptionSummary: nil)
    }
    let options = spec([choice(composed, []), choice(decomposed, [])], pairs: pairs,
                       scopes: [composed, decomposed])
    var store = try annotations(
        options,
        Evidence(declaredItemCount: 2, attachments: [first, second])
    )
    store.select(decomposed)
    #expect(store.isSelected(decomposed))
    #expect(!store.isSelected(composed))
    #expect(store.selectedChoice?.id.utf8.elementsEqual(decomposed.utf8) == true)
    #expect(options.candidate(composed)?.id.utf8.elementsEqual(composed.utf8) == true)
    store.setScope(decomposed, enabled: true)
    #expect(store.includesScope(decomposed))
    #expect(!store.includesScope(composed))
    store.manifest?.toggleFlag(decomposed)
    #expect(store.manifest?.isFlagged(decomposed) == true)
    #expect(store.manifest?.isFlagged(composed) == false)
    let answer = try #require(store.answer())
    #expect(answer.selectedChoiceId?.utf8.elementsEqual(decomposed.utf8) == true)
    #expect(answer.scopes.map { Data($0.utf8) } == [Data(decomposed.utf8)])
    #expect(answer.flaggedPairIds?.map { Data($0.utf8) } == [Data(decomposed.utf8)])
}

@Test func newRevisionClearsTheVoteButKeepsMatchingPins() throws {
    let first = try image("image-a")
    let evidence = Evidence(declaredItemCount: 1, attachments: [first])
    let pair = ComparisonPair(id: "p", name: "p", beforeAttachmentId: first.id,
                              afterAttachmentId: first.id, isException: true,
                              exceptionSummary: nil)
    let options = spec([choice("a", [first.id])], pairs: [pair], custom: true)
    let original = try request(options, evidence)
    var store = try #require(VisualAnnotationStore(request: original))
    let source = try #require(store.source(candidateId: "a", attachmentId: first.id))
    try store.placePin(on: source, at: NormalizedPoint(x: 0.5, y: 0.5))
    store.select("a")
    store.setScope("cover", enabled: true)
    store.manifest?.toggleFlag("p")
    #expect(store.reviews(original))
    let next = try request(options, evidence, revision: original.revision.revision + 1)
    #expect(!store.reviews(next))
    store.revise(next)
    #expect(store.reviews(next))
    #expect(store.selectedChoiceId == nil)
    #expect(store.scopes.isEmpty)
    #expect(store.manifest?.flaggedPairIds.isEmpty == true)
    #expect(store.pins.count == 1)
    #expect(store.answer() == nil)
}

@Test func anotherAccountNeverInheritsAnnotations() throws {
    let first = try image("image-a")
    let evidence = Evidence(declaredItemCount: 1, attachments: [first])
    let options = spec([choice("a", [first.id])])
    var store = try annotations(options, evidence)
    let source = try #require(store.source(candidateId: "a", attachmentId: first.id))
    try store.placePin(on: source, at: NormalizedPoint(x: 0.25, y: 0.75))
    store.beginNoteEdit(for: .candidate(source))
    store.setNote("Private")
    let other = try request(options, evidence, account: "other-account")
    #expect(!store.reviews(other))
    store.revise(other)
    #expect(store.reviews(other))
    #expect(store.pins.isEmpty)
    #expect(store.candidateNotes.isEmpty)
    #expect(store.editor == nil)
}

@Test func defaultFitTapPlacesAPin() throws {
    let first = try image("image-a")
    var store = try annotations(spec([choice("a", [first.id])]),
                                Evidence(declaredItemCount: 1, attachments: [first]))
    let mapper = try #require(SourceCoordinateMapper(
        sourcePixelSize: PixelSize(width: 100, height: 100), exifOrientation: .upright,
        viewportSize: PixelSize(width: 300, height: 200)
    ))
    let point = try #require(mapper.viewportToSource(.init(x: 150, y: 100)))
    #expect(mapper.viewportToSource(.init(x: 10, y: 100)) == nil)
    let source = try #require(store.source(candidateId: "a", attachmentId: first.id))
    store.placePin(on: source, at: point)
    #expect(store.pins.first?.point == point)
}

@Test func acceptsOnlyWritableUnexpiredRequests() throws {
    let first = try image("image-a")
    let evidence = Evidence(declaredItemCount: 1, attachments: [first])
    let options = spec([choice("a", [first.id])])
    let store = try annotations(options, evidence)
    let now = try Timestamp("2026-06-11T12:00:00Z")
    let deadline = try Timestamp("2026-06-11T12:00:01Z")
    let open = try request(options, evidence, expiresAt: deadline)
    #expect(open.revision.state == .open)
    #expect(store.accepts(open, at: now.date))
    #expect(try !store.accepts(request(options, evidence, features: ["future-feature"]),
                               at: now.date))
    #expect(!store.accepts(open, at: deadline.date))
}

@Test func visualReviewNeedsAnImageChoiceOrAManifest() throws {
    let picture = try image("shot")
    let evidence = Evidence(declaredItemCount: 1, attachments: [picture])
    let pair = ComparisonPair(id: "home", name: "Home", beforeAttachmentId: picture.id,
                              afterAttachmentId: nil, isException: false,
                              exceptionSummary: nil)
    #expect(try request(spec([choice("a", [picture.id])]), evidence).reviewsVisually)
    #expect(try request(spec([choice("a", [])], pairs: [pair]), evidence).reviewsVisually)
    #expect(try !request(spec([choice("a", [])]), evidence).reviewsVisually)
    #expect(try !baseRequest().reviewsVisually)
}

@Test func installedDeviceIdStaysStable() throws {
    let suite = "meatbox.tests.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let first = try DeviceId.installed(preferences)
    #expect(try DeviceId.installed(preferences) == first)
}

@Test func nonImageEvidenceCannotSatisfyManifestCoverage() throws {
    let before = try image("before")
    let after = try image("after", type: "text/plain")
    let pair = ComparisonPair(id: "page", name: "Page", beforeAttachmentId: before.id,
                              afterAttachmentId: after.id, isException: false,
                              exceptionSummary: nil)
    let options = spec([choice("approve", [], approval: true)], pairs: [pair])
    let store = try annotations(
        options,
        Evidence(declaredItemCount: 1, attachments: [before, after])
    )
    #expect(store.manifest?.visiblePairs == [pair])
    #expect(!store.canSelect("approve"))
}
