import Foundation
@testable import MeatboxCore
import Testing

@Test func pairingCodeVectors() throws {
    let account = try ServerAccount(id: AccountId("acct_example"), name: "Example",
                                    endpoint: #require(URL(string: "https://example.invalid")),
                                    key: "key")
    for (request, code) in [("pair_example", "RFR9G7QM"), ("pair_second", "R2CMN0RX")] {
        let derived = PairRequestCode.derive(requestId: request, account: account,
                                             credentialId: "cred_example",
                                             tokenHash: String(repeating: "0", count: 64))
        #expect(derived == code)
        #expect(PairRequestCode.display(code) == "\(code.prefix(4))-\(code.suffix(4))")
    }
}

@Test func serverIdentityVectors() throws {
    let nonce = "BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc"
    let key = "_RckOFqgx1tk-3jNYC-h2ZH96_drE8WO1wLqyDXp9hg"
    let signature = "-jXjHhqF43hklUen-QxP0X6JHcwEexCG6QQaEC0XmajhiAtDAJUDzBnvZhF8" +
        "AvgdwcT_422vhlpH8uNiHMhPBw"
    let endpoint = try #require(URL(string: "https://example.invalid"))
    let other = try #require(URL(string: "https://other.invalid"))
    for (name, url, challenge, valid) in [
        ("acct_example", endpoint, nonce, true), ("acct_other", endpoint, nonce, false),
        ("acct_example", other, nonce, false), ("acct_example", endpoint, key, false),
    ] {
        let identity = try ServerIdentity(accountId: AccountId(name), accountDisplayName: "Example",
                                          publicUrl: url, publicKeyEd25519: key, challenge: nonce,
                                          signature: signature)
        let verified = try? identity.verify(challenge, at: url)
        #expect((verified != nil) == valid)
    }
}

@Test func discoveryPinDecisions() throws {
    let url = try #require(URL(string: "https://example.invalid"))
    let id = try AccountId("acct_example")
    let first = ServerAccount(id: id, name: "Example", endpoint: url, key: "first")
    let second = ServerAccount(id: id, name: "Example", endpoint: url, key: "second")
    for (found, pins, count, conflict) in [
        ([first, first], [first], 1, false), ([first], [second], 1, true),
        ([first, second], [], 2, true), ([first, first], [], 1, false),
    ] {
        let candidates = ServerDiscovery.candidates(found, pins: pins)
        #expect(candidates.count == count)
        #expect(candidates.allSatisfy { $0.pinConflict == conflict })
    }
    for (pins, conflict) in [([second], true), ([first], false), ([], false)] {
        #expect(ServerDiscovery.conflicts(first, pins: pins) == conflict)
    }
}
