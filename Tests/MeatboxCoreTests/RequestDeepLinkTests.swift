import Foundation
@testable import MeatboxCore
import Testing

@Test(arguments: [
    ("acct_demo", "req_demo", "account=acct_demo&id=req_demo"),
    ("a+&=#", "r%2B*~", "account=a%2B%26%3D%23&id=r%252B*%7E"),
])
func requestLinkRoundTrip(account: String, id: String, pairs: String) throws {
    let source = try altered(mixedRequests()[0], field: "authority", key: "recipientId",
                             value: .string(account))
    let request = try altered(source, field: "identity", key: "requestId", value: .string(id))
    let card = try InboxActionController.cardLink(for: request)
    let copy = try InboxActionController.copyLink(for: request)
    #expect(card.absoluteString == "meatbox://request?\(pairs)")
    #expect(copy.absoluteString == "https://meatbox.app/request#\(pairs)")
    for url in [card, copy] {
        let link = try InboxActionController.parseRequestLink(url)
        #expect(link.accountId == request.authority.recipientId)
        #expect(link.requestId == request.identity.requestId)
        #expect(try InboxActionController.resolve(url, account: link.accountId) == link.requestId)
        #expect(throws: InboxError.wrongAccount) {
            try InboxActionController.resolve(url, account: AccountId("other"))
        }
    }
}

@Test(arguments: [
    "MEATBOX://REQUEST?", "meatbox://request/?", "https://meatbox.app/request?",
    "HTTPS://MeAtBoX.ApP/request/#", "https://meatbox.app/request/?",
])
func requestLinkDecodesOnce(prefix: String) throws {
    let url = try #require(URL(string: prefix + "id=x+%2B%252B&account=a=b"))
    let link = try InboxActionController.parseRequestLink(url)
    #expect(link.accountId.stringValue == "a=b")
    #expect(link.requestId.stringValue == "x++%2B")
}

@Test(arguments: [
    "meatbox://request", "meatbox://request#account=a&id=r",
    "meatbox://request/extra?account=a&id=r", "meatbox://request?account=a&id=r#",
    "https://meatbox.app/request?id=r#account=a", "https://meatbox.app/request?#account=a&id=r",
    "https://meatbox.app/request#account=a", "https://meatbox.app/request#account=a&account=b",
    "https://meatbox.app/request#id=r&id=s", "https://meatbox.app/request#account=a&id=r&x=y",
    "meatbox://request?account=a&id=r&", "meatbox://request?account=a&id",
    "meatbox://request?account=&id=r", "meatbox://request?account=a&id=",
    "meatbox://request?account=a&id=%FF", "meatbox://request?account=a&id=%00",
    "https://meatbox.app/request#account=a%20&id=r", "meatbox://request?account=a&id=%C3%A9",
    "https://meatbox.app:443/request#account=a&id=r", "meatbox://user:pass@request?account=a&id=r",
    "https://user@meatbox.app/request#account=a&id=r",
    "https://elsewhere.test/request#account=a&id=r",
    "http://meatbox.app/request#account=a&id=r", "https://meatbox.app/pair#account=a&id=r",
])
func invalidRequestLink(raw: String) throws {
    let url = try #require(URL(string: raw, encodingInvalidCharacters: false))
    #expect(throws: URLError(.badURL)) { try InboxActionController.parseRequestLink(url) }
    #expect(throws: InboxError.wrongAccount) {
        try InboxActionController.resolve(url, account: AccountId("a"))
    }
}

@Test(arguments: ["%", "%2", "%xz", "%FF"])
func malformedRequestLinkEscape(escape: String) {
    #expect(throws: URLError(.badURL)) { try RequestDeepLink(pairs: "account=a&id=\(escape)") }
}
