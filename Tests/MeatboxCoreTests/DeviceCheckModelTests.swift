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

private func blank(_ request: DecisionRequest) -> DraftDocument {
    DraftDocument(request: request, updatedAt: request.revision.updatedAt)
}

@Test func buildTransitions() throws {
    let request = try buildRequest()
    let spec = build("12.4")
    let actions = Gen.array(Gen.int(in: 0 ... 10), minLength: 16, maxLength: 48)
    try checkProperty(actions, seed: 23) { context, commands in
        var engine = DeviceCheckEngine(spec: spec, document: blank(request))
        engine.observe("12.4")
        var expected = [CheckStatus.untouched, .untouched]
        for action in commands {
            switch action {
            case 0 ... 7:
                let status = [CheckStatus.untouched, .later, .pass, .fail][action % 4]
                let index = action / 4
                expected[index] = status
                engine.mark(spec.checks[index].id, status)
            case 8:
                engine = DeviceCheckEngine(spec: spec, document: engine.document.synced)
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
    let shot = try store.saveScreenshot(bytes)
    var engine = DeviceCheckEngine(spec: build("12.4"), document: blank(request))
    engine.observe("12.4")
    engine.mark("launch", .pass)
    engine.mark("map", .later)
    engine.note("Tiles missing", for: "map")
    engine.screenshot(shot, for: "map")
    #expect(engine.answer(.later) == nil)
    try store.edit(engine.document)
    let reopened = DraftFileStore(account: account)
    let record = try #require(try reopened.load(request.identity.requestId,
                                                revision: request.revision.revision))
    let old = DeviceCheckEngine(spec: build("12.4"), document: record.draft)
    #expect(try reopened.screenshot(#require(old.result(for: "map").screenshot).digest) == bytes)
    #expect(old.result(for: "map").note == "Tiles missing")
    var new = DeviceCheckEngine(spec: build("12.5"), document: record.draft)
    new.observe("12.5")
    #expect(new.result(for: "launch").status == .untouched)
    #expect(new.result(for: "launch", build: "12.4").status == .pass)
    #expect(new.previousLater == ["12.4"])
    new.mark("launch", .pass)
    new.mark("map", .pass)
    new.screenshot(shot, for: "map")
    try new.uploaded(AttachmentId("old"), digest: shot.digest, build: "12.4", check: "map")
    #expect(new.answer(.approved) == nil)
    new.screenshot(nil, for: "map")
    #expect(new.answer(.approved)?.checks.last?.attachmentIds == [])
}

@Test func activityReturnLinkResolvesForItsAccount() throws {
    let request = try buildRequest()
    let now = request.revision.updatedAt.date
    let snapshot = try #require(DeviceCheckActivitySnapshot(request: request,
                                                            document: blank(request), now: now))
    let url = try #require(snapshot.returnURL)
    let account = request.authority.recipientId
    #expect(try InboxActionController.resolve(url, account: account)
        == request.identity.requestId)
    #expect(throws: InboxError.wrongAccount) {
        try InboxActionController.resolve(url, account: AccountId("other-account"))
    }
}

@Test func terminalRequestsCannotRemainPinned() throws {
    let request = try buildRequest()
    guard case let .buildCheck(spec) = request.interaction else { throw InboxError.invalidMedia }
    var engine = DeviceCheckEngine(spec: spec, document: blank(request))
    engine.observe(spec.requiredBuild)
    engine.mark(spec.checks[0].id, .later)
    let now = request.revision.updatedAt.date
    let snapshot = DeviceCheckActivitySnapshot(request: request, document: engine.document,
                                               now: now)
    #expect(snapshot?.checked == 0)
    for state in [RequestState.answered, .cancelled, .expired, .superseded, .handledElsewhere] {
        let terminal = request.updating(state)
        #expect(DeviceCheckActivitySnapshot(request: terminal, document: engine.document,
                                            now: now) == nil)
    }
}

@Test func screenshotReceiptFollowsCapturedBuild() throws {
    let request = try buildRequest()
    var engine = DeviceCheckEngine(spec: build("12.4"), document: blank(request))
    engine.observe("12.4")
    let digest = try ContentDigest("sha256:" + String(repeating: "b", count: 64))
    engine.screenshot(PresentMedia(digest: digest, byteSize: MediaCount(milliseconds: 3)),
                      for: "map")
    engine.observe("12.5")
    try engine.uploaded(AttachmentId("shot"), digest: digest, build: "12.4", check: "map")
    #expect(try engine.result(for: "map", build: "12.4").attachmentId == AttachmentId("shot"))
    #expect(engine.result(for: "map").attachmentId == nil)
    #expect(engine.document.items.count == 1)
}

@Test func submitIssuesMatchController() throws {
    let requests = try mixedRequests()
    let request = try buildRequest()
    guard case let .buildCheck(spec) = request.interaction else { throw InboxError.invalidMedia }
    var engine = DeviceCheckEngine(spec: spec, document: blank(request))
    engine.observe(spec.requiredBuild)
    for check in spec.checks {
        engine.mark(check.id, .pass)
    }
    let answer = try #require(engine.answer(.approved))
    let expired = InboxActionController.issues(for: .buildCheck(answer), request: request)
    #expect(expired.map(\.code) == ["expired"])
    let rate = try #require(requests.first { InteractionKind($0.interaction) == .rate })
    guard case let .rate(rating) = rate.interaction else { throw InboxError.invalidMedia }
    var review = MediaReviewEngine(spec: rating, document: blank(rate))
    for item in rating.items {
        review.rate(item, value: rating.scale[0])
    }
    let rated = try #require(review.answer())
    #expect(InboxActionController.issues(for: .rate(rated), request: rate).isEmpty)
    let permission = try #require(requests.first {
        InteractionKind($0.interaction) == .permission
    })
    #expect(InboxActionController.issues(for: .rate(rated), request: permission)
        .map(\.code) == ["live_confirmation"])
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
