import Foundation
@testable import MeatboxCore
import Testing

@Test func olderDraftsListEverySavedRevisionBelowCurrent() throws {
    let request = try mixedRequests()[0]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let store = DraftFileStore(account: account)
    #expect(try store.older(id, than: .max).isEmpty)
    let base = try JSONValue(encoding: DraftDocument(request: request,
                                                     updatedAt: request.revision.updatedAt))
    for revision in [1, 3, 9, 10, 12] {
        guard case var .object(fields) = base else { throw ContractError.invalid("draft") }
        fields["baseRevision"] = .number(Decimal(revision))
        fields["generalNote"] = .string("revision \(revision)")
        let draft = try JSONDecoder().decode(DraftDocument.self,
                                             from: JSONEncoder().encode(fields))
        try store.edit(draft)
    }
    try FileManager.default.createDirectory(
        at: account.drafts(id).appending(component: "07"), withIntermediateDirectories: true
    )
    let older = try store.older(id, than: 10).map(\.draft)
    #expect(older.map(\.baseRevision) == [9, 3, 1])
    #expect(older.map(\.generalNote) == ["revision 9", "revision 3", "revision 1"])
    #expect(try store.older(id, than: 1).isEmpty)
}

private func draftStore(for request: DecisionRequest, root: URL) -> DraftFileStore {
    DraftFileStore(account: AccountDirectory(root: root, accountId: request.authority.recipientId))
}

@Test func rememberWritesOnceAndOlderSkipsRequestOnlyRevisions() throws {
    let request = try mixedRequests()[0]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = draftStore(for: request, root: root)
    let renamed = try altered(request, field: "presentation", key: "title",
                              value: .string("Renamed"))
    try store.remember(request)
    try store.remember(renamed)
    #expect(try store.request(id, revision: 1) == request)
    #expect(try store.request(id, revision: 2) == nil)
    #expect(try store.older(id, than: .max).isEmpty)
}

@Test func requestRejectsMismatchedRevision() throws {
    let request = try mixedRequests()[0]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let store = DraftFileStore(account: account)
    try store.remember(request)
    let file = { (revision: UInt32) in
        account.draft(id, revision: revision).deletingLastPathComponent()
            .appending(component: "request.json")
    }
    try FileManager.default.createDirectory(at: file(2).deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: file(1), to: file(2))
    #expect(throws: InboxError.wrongAccount) { try store.request(id, revision: 2) }
    #expect(try store.request(id, revision: 1) == request)
}

private func twoSampleRankings() throws -> (DecisionRequest, [DraftDocument]) {
    let request = try mixedRequests()[5]
    guard case let .rank(spec) = request.interaction else { throw ContractError.invalid("rank") }
    let drafts = try spec.sets[0].variants.reversed().map { first in
        var engine = try BlindStudyEngine(
            spec: spec, evidence: request.evidence,
            document: DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        )
        engine.pick(first.id, as: 1)
        return engine.document
    }
    return (request, drafts)
}

private func rated(_ id: String, _ digest: ContentDigest, _ value: String) throws -> ItemDraft {
    let review = try JSONEncoder().encode(ItemReview(verdict: .rated(Score(valueId: value))))
    return ItemDraft(itemId: id, attachmentDigest: digest, note: nil, pins: [], viewport: nil,
                     playheadMs: nil, ratingDraft: String(bytes: review, encoding: .utf8))
}

@Test func storedRequestLabelsBlindTwoSampleRanking() throws {
    let (request, drafts) = try twoSampleRankings()
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = draftStore(for: request, root: root)
    try store.remember(request)
    let newer = try altered(request, field: "revision", key: "revision", value: .number(2))
    let labels = try store.request(request.identity.requestId, revision: 1) ?? newer
    #expect(drafts.map { labels.recoveryLines($0) } == [
        ["Set 1 · Sample 2, Sample 1"], ["Set 1 · Sample 1, Sample 2"],
    ])
}

@Test func fallbackBlindRankShowsNoOrder() throws {
    let (request, drafts) = try twoSampleRankings()
    let newer = try altered(request, field: "revision", key: "revision", value: .number(2))
    #expect(drafts.map { newer.recoveryLines($0) } == [
        ["Previous set 1 · Ranked in revision 1"], ["Previous set 1 · Ranked in revision 1"],
    ])
}

@Test func fallbackRateKeepsRemovedAndReplacedItems() throws {
    let request = try mixedRequests()[6]
    guard case let .rate(spec) = request.interaction else { throw ContractError.invalid("rate") }
    let (kept, removed) = (spec.items[0], spec.items[1])
    let items = try JSONValue(encoding: [kept] + spec.items.dropFirst(2))
    let newer = try altered(
        altered(request, field: "interaction", key: "items", value: items),
        field: "revision", key: "revision", value: .number(2)
    )
    let (clear, soft) = (spec.scale[0].id, spec.scale[1].id)
    var saved = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    saved.items = try [
        rated(kept.id, removed.attachmentDigest, clear),
        rated(removed.id, removed.attachmentDigest, soft),
    ]
    #expect(newer.recoveryLines(saved) == [
        "Replaced sample 1 · Score unavailable", "Replaced sample 2 · Score unavailable",
    ])
    let sighted = try altered(newer, field: "interaction", key: "blind", value: .bool(false))
    #expect(sighted.recoveryLines(saved) == [
        "Item unavailable · Score unavailable", "Item unavailable · Score unavailable",
    ])
    saved.items[0] = try rated(kept.id, kept.attachmentDigest, clear)
    #expect(newer.recoveryLines(saved) == [
        "Sample 1 · Score unavailable", "Replaced sample 1 · Score unavailable",
    ])
}

@Test func blankAskBackNeverReplacesUnsentQuestion() throws {
    let request = try mixedRequests()[0]
    var current = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    current.write(\.askBackDraft, "Which build?")
    current.write(\.askBackDraft, " \n")
    #expect(current.askBackDraft == nil)
    current.write(\.askBackDraft, "Which build?")
    let anchors = [ItemDraft(itemId: DraftDocument.askBackAnchors,
                             attachmentDigest: DraftDocument.askBackAnchorDigest,
                             note: #"["evidence"]"#, pins: [], viewport: nil, playheadMs: nil,
                             ratingDraft: nil)]
    current.items = anchors
    for blank in ["", "  "] {
        var conflict = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        conflict.askBackDraft = blank
        conflict.generalNote = "conflict"
        var restored = current
        restored.restore(conflict)
        #expect(restored.askBackDraft == "Which build?")
        #expect(restored.items == anchors)
        #expect(restored.generalNote == "conflict")
    }
}

@Test func olderConflictCopyUsesRememberedRequest() throws {
    let (request, drafts) = try twoSampleRankings()
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = draftStore(for: request, root: root)
    try store.remember(request)
    try store.receive(RemoteDraft(draftVersion: 1, draft: drafts[0], conflictBranches: [
        DraftBranch(branchId: "other", draft: drafts[1]),
    ]))
    let newer = try altered(request, field: "revision", key: "revision", value: .number(2))
    let recovered = try store.recovered(request.identity.requestId, below: 2, saved: nil)
    #expect(recovered.map(\.id) == ["1", "1:other"])
    #expect(recovered.map { ($0.request ?? newer).recoveryLines($0.draft) } == [
        ["Set 1 · Sample 2, Sample 1"], ["Set 1 · Sample 1, Sample 2"],
    ])
}

@Test func olderSkipsUnreadableRevision() throws {
    let request = try mixedRequests()[0]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let store = DraftFileStore(account: account)
    let base = try JSONValue(encoding: DraftDocument(request: request,
                                                     updatedAt: request.revision.updatedAt))
    for revision in [3, 5] {
        guard case var .object(fields) = base else { throw ContractError.invalid("draft") }
        fields["baseRevision"] = .number(Decimal(revision))
        try store.edit(JSONDecoder().decode(DraftDocument.self,
                                            from: JSONEncoder().encode(fields)))
    }
    try Data("{".utf8).write(to: account.draft(id, revision: 5))
    #expect(try store.older(id, than: 10).map(\.draft.baseRevision) == [3])
}

@Test func fallbackRateLabelsOnlyTheMatchingDigest() throws {
    let request = try mixedRequests()[6]
    guard case let .rate(spec) = request.interaction else { throw ContractError.invalid("rate") }
    let (sample, other) = (spec.items[0], spec.items[1])
    let newer = try altered(request, field: "revision", key: "revision", value: .number(2))
    let (stale, fresh) = (spec.scale[0].id, spec.scale[1].id)
    var saved = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    saved.items = try [
        rated(sample.id, other.attachmentDigest, stale),
        rated(sample.id, sample.attachmentDigest, fresh),
    ]
    #expect(newer.recoveryLines(saved) == [
        "Replaced sample 1 · Score unavailable", "Sample 1 · Score unavailable",
    ])
}
