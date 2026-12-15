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
}

@Test func refusesMalformedThreadLinks() throws {
    for link in [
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

@Test func rejectsInvalidPresentationThreadLinks() throws {
    let request = try mixedRequests()[0]
    for link in [
        "javascript:alert(1)", "file:///tmp/thread", "data:text/plain,x", "t3://thread/env",
        "http://example.invalid/thread", "https:///thread", "https://example.invalid/",
        "https://user@example.invalid/t", "https://example.invalid/a b",
        "https://example.invalid/%zz", "t3-thread://v2/env", "t3-thread://v2/env/..",
        "https://example.invalid/" + String(repeating: "x", count: 2048),
    ] {
        #expect(throws: ContractError.self) {
            try altered(request, field: "presentation", key: "threadUrl", value: .string(link))
        }
    }
}
