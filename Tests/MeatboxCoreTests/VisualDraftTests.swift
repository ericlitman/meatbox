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

@Test func inspectionIsLocalAndPreservesPendingEdits() throws {
    let request = try mixedRequests()[0]
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let store = DraftFileStore(account: account)
    let draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    var viewport = DraftViewport()
    viewport.panOffset = try NormalizedPoint(x: 0.25, y: 0.75)
    viewport.viewedItemId = "after-9"
    viewport.pairId = "9"
    viewport.showingAllPairs = true
    viewport.actualPixels = true
    viewport.flipInPlace = true
    viewport.inspecting = true
    viewport.zoomScale = 2
    viewport.scrollAnchor = "114"
    try store.saveViewport(viewport, for: draft)
    let first = try #require(try store.load(draft.requestId, revision: draft.baseRevision))
    #expect(first.viewport == viewport)
    #expect(!first.unsynced)
    #expect(first.draft == draft)
    try store.edit(draft) { $0.generalNote = "Keep the sky" }
    viewport.zoomScale = 4
    try store.saveViewport(viewport, for: draft)
    let saved = try #require(try store.load(draft.requestId, revision: draft.baseRevision))
    #expect(saved.unsynced)
    #expect(saved.viewport == viewport)
    #expect(saved.draft.generalNote == "Keep the sky")
}

@Test func oldViewportStillDecodes() throws {
    let data = Data(#"{"zoomScale":2,"viewedItemId":"a"}"#.utf8)
    let saved = try JSONDecoder().decode(DraftViewport.self, from: data)
    #expect(saved.zoomScale == 2)
    #expect(saved.viewedItemId == "a")
    #expect(saved.pairId == nil)
}

@Test func receiptInspectionKeepsSubmittedPinsSeparateFromTheViewedChoice() throws {
    let left = try image("left")
    let right = try image("right", hash: "b")
    let options = spec([choice("a", [left.id]), choice("b", [right.id])])
    let evidence = Evidence(declaredItemCount: 2, attachments: [left, right])
    var edit = try annotations(options, evidence)
    let source = try #require(edit.source(candidateId: "b", attachmentId: right.id))
    edit.select("a")
    edit.inspect("b")
    try edit.placePin(on: source, at: NormalizedPoint(x: 0.75, y: 0.5))
    #expect(edit.editor == nil)
    edit.beginNoteEdit(for: .pin(1))
    edit.setNote("Right edge")
    let answer = try #require(edit.answer())
    var receipt = try annotations(options, evidence)
    receipt.restore(VisualDraft(answer))
    receipt.inspect("b")
    #expect(receipt.selectedChoiceId == "a")
    #expect(receipt.pins(for: source).first?.note == "Right edge")
    #expect(receipt.answer() == answer)
}

@Test func scrollAnchorUpdatesOnlyOnEffectiveChanges() {
    struct Entry {
        let initial: String?
        let offset: Double
        let changed: Bool
        let expected: String?
    }

    let cases: [Entry] = [
        Entry(initial: nil, offset: 0, changed: false, expected: nil),
        Entry(initial: nil, offset: -0.0, changed: false, expected: nil),
        Entry(initial: nil, offset: -12.5, changed: false, expected: nil),
        Entry(initial: nil, offset: 240.0, changed: true, expected: "240.0"),
        Entry(initial: "240.0", offset: 240.0, changed: false, expected: "240.0"),
        Entry(initial: "240.0", offset: 0, changed: true, expected: nil),
        Entry(initial: "240.0", offset: -5.0, changed: true, expected: nil),
        Entry(initial: "0.0", offset: 0, changed: true, expected: nil),
        Entry(initial: "240.0", offset: .nan, changed: false, expected: "240.0"),
        Entry(initial: "240.0", offset: .infinity, changed: false, expected: "240.0"),
        Entry(initial: "240.0", offset: -.infinity, changed: false, expected: "240.0"),
    ]
    for entry in cases {
        var viewport = DraftViewport()
        viewport.scrollAnchor = entry.initial
        let changed = viewport.updateScrollAnchor(offset: entry.offset)
        #expect(changed == entry.changed)
        #expect(viewport.scrollAnchor == entry.expected)
    }

    var returning = DraftViewport()
    let setPositive = returning.updateScrollAnchor(offset: 240.0)
    #expect(setPositive)
    let repeatPositive = returning.updateScrollAnchor(offset: 240.0)
    #expect(!repeatPositive)
    let clearedToZero = returning.updateScrollAnchor(offset: 0)
    #expect(clearedToZero)
    let repeatZero = returning.updateScrollAnchor(offset: 0)
    #expect(!repeatZero)
    #expect(returning.scrollAnchor == nil)

    var legacy = DraftViewport()
    legacy.scrollAnchor = "0.0"
    let clearedLegacy = legacy.updateScrollAnchor(offset: 0)
    #expect(clearedLegacy)
    #expect(legacy.scrollAnchor == nil)
    let repeatLegacy = legacy.updateScrollAnchor(offset: 0)
    #expect(!repeatLegacy)
    #expect(legacy.scrollAnchor == nil)
}

@Test func clearingScrollAnchorPersistsWithoutDisturbingViewportOrDraft() throws {
    let request = try mixedRequests()[0]
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let store = DraftFileStore(account: account)
    let draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    try store.edit(draft) { $0.generalNote = "Keep the framing" }
    var viewport = DraftViewport()
    viewport.zoomScale = 2.5
    viewport.panOffset = try NormalizedPoint(x: 0.4, y: 0.6)
    let setPositive = viewport.updateScrollAnchor(offset: 240.0)
    #expect(setPositive)
    try store.saveViewport(viewport, for: draft)
    let saved = try #require(try store.load(draft.requestId, revision: draft.baseRevision))
    #expect(saved.viewport.scrollAnchor == "240.0")
    #expect(saved.unsynced)
    let clearedAnchor = viewport.updateScrollAnchor(offset: 0)
    #expect(clearedAnchor)
    try store.saveViewport(viewport, for: draft)
    let cleared = try #require(try store.load(draft.requestId, revision: draft.baseRevision))
    #expect(cleared.viewport.scrollAnchor == nil)
    #expect(cleared.viewport.zoomScale == 2.5)
    #expect(cleared.viewport.panOffset == viewport.panOffset)
    #expect(cleared.draft.generalNote == "Keep the framing")
    #expect(cleared.unsynced)
}
