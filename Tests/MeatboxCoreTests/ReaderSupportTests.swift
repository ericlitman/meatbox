import Foundation
@testable import MeatboxCore
import Testing

@Test func appLinkFollowsContractValidation() throws {
    let row = try fixture("build-check.json", as: [JSONValue].self)[0]
    guard case var .object(interaction) = row["request"]?["interaction"] else {
        throw ContractError.invalid("interaction")
    }
    let links = [
        ("https://testflight.apple.com/join/a", true), ("ITMS-BETA://beta.apple.com/a", true),
        ("https://user:pass@example.org", false), ("https://a@b@example.org", false),
        ("http://example.org", false), ("ftp://example.org", false),
        ("https://example.org:", false), ("https://", false),
    ]
    for (link, valid) in links {
        interaction["appLinkUrl"] = .string(link)
        let spec = try JSONDecoder().decode(BuildCheckSpec.self,
                                            from: JSONEncoder().encode(interaction))
        #expect(spec.appLink?.absoluteString == (valid ? link : nil), "\(link)")
    }
}

@Test func textPreviewStopsAtUTF8Boundary() throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appending(component: "note.txt")
    let text = "ab\u{1F600}e\u{301}"
    try Data(text.utf8).write(to: file)
    for limit in 0 ... text.utf8.count + 1 {
        let preview = try #require(try TextPreview(contentsOf: file, byteLimit: limit))
        #expect(preview.truncated == (limit < text.utf8.count))
        #expect(text.utf8.starts(with: preview.text.utf8))
        #expect(preview.text.utf8.count > limit - 4)
    }
    try Data([0x61, 0xFF, 0x62]).write(to: file)
    #expect(try TextPreview(contentsOf: file) == nil)
}

@Test func textPreviewAcceptsExtremeLimits() throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appending(component: "note.txt")
    try Data("abc".utf8).write(to: file)
    let whole = try #require(try TextPreview(contentsOf: file, byteLimit: .max))
    #expect(whole.text == "abc" && !whole.truncated)
    for limit in [-1, Int.min] {
        #expect(throws: InboxError.invalidMedia) { try TextPreview(
            contentsOf: file,
            byteLimit: limit
        ) }
    }
}

private func note(_ key: String, _ digest: ContentDigest, _ text: String) -> ItemDraft {
    ItemDraft(itemId: key, attachmentDigest: digest, note: text, pins: [], viewport: nil,
              playheadMs: nil, ratingDraft: nil)
}

@Test func rateRecoveryMatchesItemAndDigest() throws {
    let request = try mixedRequests()[6]
    guard case let .rate(spec) = request.interaction else { throw ContractError.invalid("rate") }
    let (first, replaced, broken) = (spec.items[0], spec.items[1], spec.items[2])
    let whole = request.revision.contentDigest
    var saved = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    saved.items = [
        note("rating:\(first.id)", first.attachmentDigest, "#\(spec.scale[0].id)"),
        note("rating:\(replaced.id)", first.attachmentDigest, "#\(spec.scale[1].id)"),
        note("rating:\(broken.id)", broken.attachmentDigest, "broken"),
        note("reason:\(broken.id)", broken.attachmentDigest, "Clipped audio"),
        note("earlyStop", whole, "yes"),
        note("feedback", whole, "Too quiet overall"),
    ]
    #expect(request.recoveryLines(saved) == [
        "Sample 1 · \(spec.scale[0].label)",
        "Sample 3 · Broken · Clipped audio",
        "Stopped early · Too quiet overall",
    ])
}

@Test func rankRecoveryShowsPositionsOnlyForTheSameRevision() throws {
    let request = try mixedRequests()[5]
    guard case let .rank(spec) = request.interaction else { throw ContractError.invalid("rank") }
    let newer = try altered(request, field: "revision", key: "revision", value: .number(2))
    let whole = request.revision.contentDigest
    let (ordered, broken) = (spec.sets[0], spec.sets[1])
    let order = try JSONValue(encoding: ordered.variants.reversed().map(\.id)).canonicalJSON()
    var saved = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    saved.items = [
        note("rank:\(ordered.id)", whole, order),
        note("broken:\(broken.id)", whole, "yes"),
        note("reason:\(broken.id)", whole, "Silent clip"),
        note("feedback", whole, "Stopped at set 2"),
    ]
    let samples = ordered.variants.indices.reversed().map { "Sample \($0 + 1)" }
    #expect(request.recoveryLines(saved) == [
        "Set 1 · \(samples.joined(separator: ", "))",
        "Set 2 · Broken · Silent clip",
        "Stopped early · Stopped at set 2",
    ])
    #expect(newer.recoveryLines(saved) == [
        "Set 1 · ranking saved for revision 1",
        "Set 2 · Broken · Silent clip",
        "Stopped early · Stopped at set 2",
    ])
}

@Test func recoverySummarizesWithoutRawKeys() throws {
    let request = try mixedRequests()[7]
    guard case let .buildCheck(spec) = request.interaction else {
        throw ContractError.invalid("build check")
    }
    let whole = request.revision.contentDigest
    let check = spec.checks[0]
    var saved = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    saved.generalNote = "Private"
    saved.askBackDraft = "Which build?"
    saved.items = [
        note("observedBuild", whole, "42"),
        note("check:\(check.id)", whole, "fail"),
        note("note:\(check.id)", whole, "Crashes on launch"),
        note("disposition", whole, "needsChanges"),
        note(DraftDocument.askBackAnchors, whole, "[]"),
    ]
    let lines = request.recoveryLines(saved)
    #expect(lines == [
        "Note · Private", "Question · Which build?", "Build tested · 42",
        "\(check.label) · Fail · Crashes on launch", "Verdict · Needs changes",
    ])
}

@Test func olderRevisionsKeepConflictBranches() throws {
    let request = try mixedRequests()[0]
    let id = request.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftFileStore(account: AccountDirectory(root: root,
                                                         accountId: request.authority.recipientId))
    var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    draft.generalNote = "server"
    var branch = draft
    branch.generalNote = "mine"
    try store.receive(RemoteDraft(draftVersion: 1, draft: draft,
                                  conflictBranches: [DraftBranch(branchId: "b1", draft: branch)]))
    let older = try store.older(id, than: 2)
    #expect(older.map(\.draft.baseRevision) == [1])
    #expect(older.first?.conflictBranches.map(\.branchId) == ["b1"])
    #expect(older.first?.conflictBranches.first?.draft.generalNote == "mine")
}
