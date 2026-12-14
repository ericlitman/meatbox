import Foundation
@testable import MeatboxCore
import TearPBT
import Testing

private func image(
    _ id: String, hash: String = "a", missing: Bool = false
) throws -> MeatboxCore.Attachment {
    let digest = try ContentDigest("sha256:" + String(repeating: hash, count: 64))
    let count = try JSONDecoder().decode(MediaCount.self, from: Data("42".utf8))
    let present = PresentMedia(digest: digest, byteSize: count)
    return try MeatboxCore.Attachment(id: AttachmentId(id), mediaType: "image/png", label: nil,
                                      accessibleDescription: id, asOf: nil, widthPx: 100,
                                      heightPx: 100,
                                      durationMs: nil, blindSafe: false,
                                      availability: missing ? .missing(.init(reason: "Absent"))
                                          : .present(present))
}

private func choice(_ id: String, _ ids: [AttachmentId], approval: Bool = false) -> Choice {
    Choice(id: id, label: id, effect: id, attachmentIds: ids, nonBindingEstimate: nil,
           requiresFullCoverage: approval)
}

private func spec(_ choices: [Choice], pairs: [ComparisonPair]? = nil) -> ChoiceSpec {
    ChoiceSpec(choices: choices, allowCustomResponse: false, optionalScopes: ["cover"],
               recommendedChoiceId: nil, wrapUpChoiceId: nil,
               comparisonManifest: pairs.map { ComparisonManifest(pairs: $0) })
}

private func validate(_ store: VisualAnnotationStore, answer: ChoiceAnswer) throws {
    let rows = try fixture("choice-direction-with-price.json", as: [FixtureRow].self)
    guard case let .supported(base) = rows[0].request else { throw ContractError.invalid("base") }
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
    var store = VisualAnnotationStore(spec: options, evidence: evidence)
    let source = try #require(store.source(candidateId: "b", attachmentId: second.id))
    store.inspect("b")
    #expect(store.viewedCandidateId == "b")
    #expect(store.scopes.isEmpty)
    let point = try NormalizedPoint(x: 0.2, y: 0.4)
    store.placePin(on: source, at: point)
    #expect(!store.keyboardFocusRequested)
    store.beginNoteEdit(for: .pin(1))
    #expect(store.keyboardFocusRequested)
    store.setNote("Roofline")
    let moved = try NormalizedPoint(x: 0.6, y: 0.3)
    store.movePin(1, to: moved)
    #expect(!store.keyboardFocusRequested)
    store.placePin(on: source, at: point)
    store.beginNoteEdit(for: .pin(2))
    store.removePin(2)
    #expect(!store.keyboardFocusRequested)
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
    try validate(store, answer: answer)
    let replacement = try image("image-b", hash: "b")
    store.revise(spec: options, evidence: Evidence(declaredItemCount: 2,
                                                   attachments: [first, replacement]))
    #expect(try store.isStale(#require(store.pins.first)))
    #expect(try store.isStale(#require(store.candidateNotes.first)))
    #expect(store.scopes.isEmpty)
    store.select("b")
    let updated = try #require(store.answer())
    #expect(updated.pins == nil)
    #expect(updated.candidateNotes == nil)
}

private func review(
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
    return VisualAnnotationStore(spec: options, evidence: Evidence(declaredItemCount: declared,
                                                                   attachments: attachments))
}

@Test func manifestStartsWithExceptionsAndGuardsEveryApproval() throws {
    var store = try review()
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
    var missing = try review(missing: "before-14")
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
            let store = try review(
                count: count,
                missing: "\(side)-\(count)",
                declared: UInt32(count)
            )
            try context.assert(!store.canSelect("approve"))
            try context.assert(store.manifest?.visiblePairs.last?.id == "\(count)")
        }
        let mismatch = try review(count: count, declared: UInt32(count + 1))
        try context.assert(!mismatch.canSelect("approve"))
    }
}

@Test func sixAfterImagesPermitOnlyDirection() throws {
    let images = try (1 ... 6).map { try image("after-\($0)") }
    let evidence = Evidence(declaredItemCount: 6, attachments: images)
    let directions = images.map { choice($0.id.stringValue, [$0.id]) }
    var store = VisualAnnotationStore(spec: spec(directions), evidence: evidence)
    store.select("after-2")
    try validate(store, answer: #require(store.answer()))
    let pairs = images.map {
        ComparisonPair(id: $0.id.stringValue, name: $0.id.stringValue, beforeAttachmentId: nil,
                       afterAttachmentId: $0.id, isException: false, exceptionSummary: nil)
    }
    let approval = choice("approve", images.map(\.id), approval: true)
    for options in [spec([approval]), spec([approval], pairs: pairs)] {
        let attempt = VisualAnnotationStore(spec: options, evidence: evidence)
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
