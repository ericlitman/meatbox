import Foundation
@testable import MeatboxCore
import Testing

private func linked(_ link: String) throws -> DecisionRequest {
    try altered(
        mixedRequests()[0],
        field: "returnRoute",
        key: "verifiedConversationLink",
        value: .string(link)
    )
}

@Test func opensTheThreadLinkTheHarnessWrites() throws {
    let link = "t3-thread://v2/e2c1a9b4-3f6d-4a8e-9b71-5d0c2f8e6a13/"
        + "thread%3Adelegated-task%3Acommand%253Amcp%253A0f6b2d4e-8a1c-4e3b-9d57-a2c4e6f80b19"
        + "%253Adelegate-task%253Ameat-9-head-4"
    let url = try #require(InboxActionController.openSource(for: linked(link)))
    #expect(url.absoluteString == link)
    let links = try ThreadLinkResolver(#require(URL(string: "t3-thread://v2/env/thread")))
    #expect(links.openCandidates.map(\.absoluteString) == [
        "t3code://threads/env/thread", "https://app.t3.codes/threads/env/thread",
    ])
    #expect(links.portableCopyURL.absoluteString == "https://app.t3.codes/threads/env/thread")
}

@Test func refusesMalformedThreadLinks() throws {
    for link in [
        "https://example.invalid/a b",
        "https://user:secret@example.invalid/thread",
        "t3://user@thread/env",
        "t3:///missing",
        "t3-thread://v1/env/thread",
        "t3-thread://v2/env/thread/extra",
        "t3-thread://v2/env/",
        "t3-thread://v2/env",
        "t3-thread://v2//thread",
        "t3-thread://user@v2/env/thread",
        "t3-thread://user:secret@v2/env/thread",
        "t3-thread://v2:123/env/thread",
        "t3-thread://v2/env/thread?extra=1",
        "t3-thread://v2/env/thread#frag",
        "t3-thread://v2/env/thread%3a",
        "t3-thread://v2/env/%41",
        "t3-thread://v2/env/%2E%2E",
        "t3-thread://v2/env/..",
        "t3-thread://v2/env/a%2",
        "t3-thread://V2/env/thread",
    ] {
        #expect(try InboxActionController.openSource(for: linked(link)) == nil, "\(link)")
    }
}

@Test func keepsHttpsAndT3Links() throws {
    for link in ["https://example.invalid/thread", "t3://thread/env"] {
        #expect(try InboxActionController.openSource(for: linked(link))?.absoluteString == link)
    }
    #expect(try InboxActionController.openSource(for: linked("ftp://example.invalid/x")) == nil)
}

@Test func opensOriginalThreadAfterHandoff() throws {
    let route = try linked("t3-thread://v2/env/next")
    for link in ["t3-thread://v2/env/original%3A1", "https://example.invalid/thread/1"] {
        let request = try altered(route, field: "presentation", key: "threadUrl",
                                  value: .string(link))
        #expect(try request.canonicalContent() == route.canonicalContent())
        for state in ["open", "waitingForReply", "answered"] {
            let current = try altered(
                request,
                field: "revision",
                key: "state",
                value: .string(state)
            )
            #expect(InboxActionController.openSource(for: current)?.absoluteString == link)
        }
    }
}

private struct ThreadLinkVectors: Decodable {
    let valid: [String]
    let invalid: [String]
}

@Test func validatesPresentationThreadLinksLikeRust() throws {
    let request = try mixedRequests()[0]
    let vectors = try fixture("thread-urls.json", as: ThreadLinkVectors.self)
    let long = "https://example.invalid/" + String(repeating: "x", count: 2048)
    #expect(try SourceURL(long).stringValue == long)
    for link in vectors.invalid + [long] {
        #expect(throws: ContractError.self, "\(link)") {
            try altered(request, field: "presentation", key: "threadUrl", value: .string(link))
        }
    }
    for link in vectors.valid {
        let linked = try altered(request, field: "presentation", key: "threadUrl",
                                 value: .string(link))
        #expect(linked.presentation.threadUrl?.stringValue == link)
    }
}

@Test func opensLongCanonicalReturnLinks() throws {
    let link = "t3-thread://v2/env/" + String(repeating: "t", count: 2048)
    #expect(throws: ContractError.self) { try ThreadURL(link) }
    #expect(try InboxActionController.openSource(for: linked(link))?.absoluteString == link)
}

@Test func receiptConversationUsesCurrentVerifiedRouteOnly() throws {
    let source = try linked("https://example.invalid/old")
    let current = try altered(source.updating(.cancelled), field: "returnRoute",
                              key: "verifiedConversationLink", value: .string("t3://thread/new"))
    #expect(InboxActionController.openSource(for: current)?.absoluteString == "t3://thread/new")
    let standalone = try altered(current, field: "returnRoute", key: "verifiedConversationLink",
                                 value: .null)
    #expect(InboxActionController.openSource(for: standalone) == nil)
    #expect(try InboxActionController.copyLink(for: standalone).scheme == "https")
    #expect(try InboxActionController.cardLink(for: standalone).scheme == "meatbox")
}

@MainActor
@Test(arguments: [
    ([true], true, ["t3code://threads/env/thread"]),
    (
        [false, true],
        true,
        ["t3code://threads/env/thread", "https://app.t3.codes/threads/env/thread"]
    ),
    (
        [false, false],
        false,
        ["t3code://threads/env/thread", "https://app.t3.codes/threads/env/thread"]
    ),
])
func opensThreadCandidatesWhenCompletionRunsOffMainThread(
    outcomes: [Bool],
    expectedResult: Bool,
    expectedTried: [String]
) async throws {
    let links = try ThreadLinkResolver(#require(URL(string: "t3-thread://v2/env/thread")))
    var tried: [String] = []
    let opened = await links.open { url, done in
        #expect(Thread.isMainThread)
        let accepted = tried.count < outcomes.count ? outcomes[tried.count] : false
        tried.append(url.absoluteString)
        DispatchQueue.global().async {
            #expect(!Thread.isMainThread)
            done(accepted)
        }
    }
    #expect(opened == expectedResult)
    #expect(tried == expectedTried)
}

@Test func conversationLinkSyncKeepsTheCardRevision() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let artifact = try altered(mixedRequests()[2], field: "returnRoute",
                               key: "verifiedConversationLink", value: .null)
    let account = AccountDirectory(root: root, accountId: artifact.authority.recipientId)
    let server = ReplayTransport(snapshot([artifact]))
    let engine = try SyncEngine(account: account, transport: server)
    try await engine.synchronize()
    #expect(InboxActionController.openSource(for: artifact) == nil)
    let link = "t3-thread://v2/environment/thread"
    let linked = try altered(
        artifact,
        field: "presentation",
        key: "threadUrl",
        value: .string(link)
    )
    let delta = SyncChange(seq: 3, request: .supported(linked), deliveryState: nil, draft: nil)
    let page = SyncPage(cursor: 3, hasMore: false, configVersion: 1, changes: [delta])
    await server.compact(snapshot([artifact], cursor: 2), pages: [page])
    async let first: Void = engine.synchronize()
    async let second: Void = engine.synchronize()
    _ = try await (first, second)
    let cache = try await engine.current().0
    let stored = try #require(cache.requests[artifact.identity.requestId])
    #expect(stored.revision == artifact.revision)
    #expect(InboxActionController.openSource(for: stored)?.absoluteString == link)
}
