import Foundation
@testable import MeatboxCore
import TearPBT
import Testing

private func buildRequest() throws -> DecisionRequest {
    try #require(mixedRequests().first {
        if case .buildCheck = $0.interaction {
            return true
        }
        return false
    })
}

private func build(_ number: String) -> BuildCheckSpec {
    BuildCheckSpec(requiredBuild: number, checks: [
        BuildCheck(id: "launch", label: "Launch"),
        BuildCheck(id: "map", label: "Show map"),
    ], previousLaterFromBuild: nil, appLinkUrl: "https://testflight.apple.com/join/example")
}

@Test func buildTransitions() throws {
    let request = try buildRequest()
    let spec = build("12.4")
    let actions = Gen.array(Gen.int(in: 0 ... 10), minLength: 16, maxLength: 48)
    try checkProperty(actions, seed: 23) { context, commands in
        var engine = try DeviceCheckEngine(spec: spec)
        engine.observe("12.4")
        var expected = [CheckStatus.untouched, .untouched]
        var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        for action in commands {
            switch action {
            case 0 ... 7:
                let status = [CheckStatus.untouched, .later, .pass, .fail][action % 4]
                let index = action / 4
                expected[index] = status
                engine.mark(spec.checks[index].id, status)
            case 8:
                try draft.setReview(engine.progress)
                engine = try DeviceCheckEngine(spec: spec, draft: draft.synced)
            case 9:
                engine.observe("12.3")
                engine.mark("launch", .pass)
                try context.assert(engine.answer(.approved) == nil)
                engine.observe("12.4")
            default:
                try context.assert(engine.spec.testFlightLink?.scheme == "https")
            }
            try context.assert(engine.answer(.later)?.checks.map(\.result) == expected)
            try context.assert((engine.answer(.approved) != nil) == (expected == [.pass, .pass]))
        }
    }
}

@Test func screenshotAndBuildReplacement() throws {
    let request = try buildRequest()
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let store = DraftFileStore(account: account)
    let bytes = Data("synthetic screenshot".utf8)
    let digest = try store.saveScreenshot(bytes)
    var engine = try DeviceCheckEngine(spec: build("12.4"))
    engine.observe("12.4")
    engine.mark("launch", .pass)
    engine.mark("map", .later)
    engine.screenshot(digest, for: "map")
    #expect(engine.answer(.later) == nil)
    var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    try draft.setReview(engine.progress)
    try store.edit(draft)
    let reopened = DraftFileStore(account: account)
    let record = try #require(try reopened.load(draft.requestId, revision: draft.baseRevision))
    let old = try DeviceCheckEngine(spec: build("12.4"), draft: record.draft)
    #expect(try reopened.screenshot(#require(old.result(for: "map").screenshot)) == bytes)
    var new = try DeviceCheckEngine(spec: build("12.5"), draft: record.draft)
    new.observe("12.5")
    #expect(new.result(for: "launch").status == .untouched)
    #expect(new.resultsByBuild["12.4"]?["launch"]?.status == .pass)
    #expect(new.previousLater == ["12.4"])
    new.mark("launch", .pass)
    new.mark("map", .pass)
    new.screenshot(digest, for: "map")
    try new.uploaded(AttachmentId("old"), digest: digest, build: "12.4", check: "map")
    #expect(new.answer(.approved) == nil)
    new.screenshot(nil, for: "map")
    #expect(new.answer(.approved)?.checks.last?.attachmentIds == [])
}

@Test func activityReturnLinkResolvesForItsAccount() throws {
    let request = try buildRequest()
    guard case let .buildCheck(spec) = request.interaction else { throw InboxError.invalidMedia }
    let engine = try DeviceCheckEngine(spec: spec)
    let now = request.revision.updatedAt.date
    let snapshot = try #require(DeviceCheckActivitySnapshot(request: request, engine: engine,
                                                            now: now))
    let url = try #require(snapshot.returnURL)
    let account = request.authority.recipientId
    #expect(try InboxActionController.resolve(url, account: account)
        == request.identity.requestId)
    #expect(throws: InboxError.wrongAccount) {
        try InboxActionController.resolve(url, account: AccountId("other-account"))
    }
}

private struct Offline: DraftTransport {
    func putDraft(_: DraftDocument, expectedVersion _: UInt64) throws -> RemoteDraft {
        throw URLError(.notConnectedToInternet)
    }
}

@Test func peerScreenshotReplacementDropsStaleReceipt() throws {
    let request = try buildRequest()
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftFileStore(account: AccountDirectory(root: root,
                                                         accountId: request.authority.recipientId))
    let document = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    let draft = ReviewDraft(document: document, store: store,
                            sync: DraftSyncCoordinator(store: store, transport: Offline()))
    let old = try ContentDigest("sha256:" + String(repeating: "a", count: 64))
    let new = try ContentDigest("sha256:" + String(repeating: "c", count: 64))
    var base = try DeviceCheckEngine(spec: build("12.4"))
    base.observe("12.4")
    base.screenshot(old, for: "map")
    var peer = base
    peer.screenshot(new, for: "map")
    var mine = base
    try mine.uploaded(AttachmentId("shot-a"), digest: old, build: "12.4", check: "map")
    _ = try draft.save(peer.progress, from: base.progress)
    let merged = try draft.save(mine.progress, from: base.progress)
    let stored = try #require(try draft.latest(DeviceCheckEngine.Progress.self))
    for progress in [merged, stored] {
        let observation = progress.resultsByBuild["12.4"]?["map"]
        #expect(observation?.screenshot == new && observation?.attachmentId == nil)
    }
}

@Test func terminalRequestsCannotRemainPinned() throws {
    let request = try buildRequest()
    guard case let .buildCheck(spec) = request.interaction else { throw InboxError.invalidMedia }
    var engine = try DeviceCheckEngine(spec: spec)
    engine.observe(spec.requiredBuild)
    engine.mark(spec.checks[0].id, .later)
    let now = request.revision.updatedAt.date
    let snapshot = DeviceCheckActivitySnapshot(request: request, engine: engine, now: now)
    #expect(snapshot?.checked == 0)
    for state in [RequestState.answered, .cancelled, .expired, .superseded, .handledElsewhere] {
        let terminal = request.updating(state)
        #expect(DeviceCheckActivitySnapshot(request: terminal, engine: engine, now: now) == nil)
    }
}

@Test func screenshotReceiptFollowsCapturedBuild() throws {
    var engine = try DeviceCheckEngine(spec: build("12.4"))
    engine.observe("12.4")
    let digest = try ContentDigest("sha256:" + String(repeating: "b", count: 64))
    engine.screenshot(digest, for: "map")
    engine.observe("12.5")
    try engine.uploaded(AttachmentId("shot"), digest: digest, build: "12.4", check: "map")
    #expect(try engine.resultsByBuild["12.4"]?["map"]?.attachmentId == AttachmentId("shot"))
    #expect(engine.result(for: "map").attachmentId == nil)
}

@Test func appLinkRejectsUnencodedCharacters() {
    let links = [("https://testflight.apple.com/join/ex ample", false),
                 ("https://testflight.apple.com/join/example", true),
                 ("itms-beta://beta.itunes.apple.com/v1/app/1", true),
                 ("https://user@testflight.apple.com/join/example", false)]
    for (link, valid) in links {
        let spec = BuildCheckSpec(requiredBuild: "1", checks: [], previousLaterFromBuild: nil,
                                  appLinkUrl: link)
        #expect((spec.testFlightLink != nil) == valid, "\(link)")
    }
}
