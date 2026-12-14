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
    let set = spec.sets[0]
    let drafts = try set.variants.reversed().map { first in
        var saved = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        let order = try JSONValue(encoding: [first.id]).canonicalJSON()
        saved.items = [note("rank:\(set.id)", request.revision.contentDigest, order)]
        return saved
    }
    return (request, drafts)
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
    saved.items = [
        note("rating:\(kept.id)", removed.attachmentDigest, "#\(clear)"),
        note("rating:\(removed.id)", removed.attachmentDigest, "#\(soft)"),
    ]
    #expect(newer.recoveryLines(saved) == [
        "Replaced sample 1 · Score · \(clear)", "Replaced sample 2 · Score · \(soft)",
    ])
    let sighted = try altered(newer, field: "interaction", key: "blind", value: .bool(false))
    #expect(sighted.recoveryLines(saved) == [
        "\(kept.id) · Score · \(clear)", "\(removed.id) · Score · \(soft)",
    ])
    saved.items[0] = note("rating:\(kept.id)", kept.attachmentDigest, "#\(clear)")
    #expect(newer.recoveryLines(saved) == [
        "Sample 1 · Score · \(clear)", "Replaced sample 1 · Score · \(soft)",
    ])
}
