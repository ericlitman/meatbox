import Foundation
@testable import MeatboxCore
import Testing

@Test func unfinishedVisualReviewSurvivesReopening() throws {
    let first = try image("image-a")
    let second = try image("image-b")
    let evidence = Evidence(declaredItemCount: 2, attachments: [first, second])
    let options = spec([choice("a", [first.id]), choice("b", [second.id])])
    var store = try annotations(options, evidence)
    let source = try #require(store.source(candidateId: "b", attachmentId: second.id))
    store.select("a")
    store.setScope("cover", enabled: true)
    try store.placePin(on: source, at: NormalizedPoint(x: 0.25, y: 0.75))
    store.beginNoteEdit(for: .pin(1))
    store.setNote("Seam")
    store.beginNoteEdit(for: .candidate(source))
    store.setNote("Keep the trim")
    let request = try #require(mixedRequests().first)
    var document = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    document.setVisualDraft(store.draft)
    let saved = try #require(document.visualDraft)
    var reopened = try annotations(options, evidence)
    reopened.restore(saved)
    #expect(reopened.answer() == store.answer())
    #expect(reopened.draft == store.draft)
    try reopened.placePin(on: source, at: NormalizedPoint(x: 0.5, y: 0.5))
    #expect(reopened.pins.map(\.number) == [1, 2])
}

@Test func flaggedPairsSurviveReopening() throws {
    let manifest = try #require(manifestReview().manifest)
    var store = try manifestReview()
    store.manifest?.toggleFlag(manifest.pairs[0].id)
    var reopened = try manifestReview()
    reopened.restore(store.draft)
    #expect(reopened.manifest?.flaggedPairIds == [manifest.pairs[0].id])
}
