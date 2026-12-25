import Foundation
@testable import MeatboxCore
import Testing

private let syntheticToken = String(repeating: "Ab-", count: 14) + "z"
private let address = "https://EXAMPLE.invalid:443/team/"
private let link = "meatbox://pair?url=\(address)&token=\(syntheticToken)"

@Test func linksAndFullTokensPreserveCaseAndSelectOneServer() throws {
    let invitation = try PairingInvitation(link, server: MeatboxRuntime.defaultEndpoint)
    #expect(invitation.endpoint.absoluteString == "https://example.invalid/team")
    #expect(invitation.code == .token(syntheticToken))
    let bare = try PairingInvitation(syntheticToken, server: address)
    #expect(bare.code == invitation.code)
    #expect(bare.endpoint == invitation.endpoint)
    #expect(throws: PairingProblem.address) { try PairingInvitation("abcd-1234") }
}

@Test func rejectAmbiguousLinksAndRequestRoutes() {
    for invalid in [
        link + "&token=duplicate", link + "&url=duplicate", link + "#fragment",
        "meatbox://pair?url=\(address)", "meatbox://pair?token=\(syntheticToken)",
        "meatbox://request?url=\(address)&token=\(syntheticToken)", "meatbox://pair?url=&token=",
    ] {
        #expect(throws: PairingProblem.self) { try PairingInvitation(invalid, server: address) }
    }
}

@Test func physicalPhoneDoesNotUseLoopback() throws {
    for server in [
        "http://localhost", MeatboxRuntime.defaultEndpoint, "https://[::1]", "https://127.8.9.10",
    ] {
        #expect(throws: PairingProblem.loopback) {
            try PairingInvitation(syntheticToken, server: server, physicalPhone: true)
        }
    }
    for server in ["https://127.example.invalid", "https://127.0.0.1.example.invalid"] {
        let invitation = try PairingInvitation(syntheticToken, server: server, physicalPhone: true)
        #expect(invitation.endpoint.host() == String(server.dropFirst(8)))
    }
}

private func syntheticOffer(manages: Bool, kind: String) throws -> PairingOffer {
    let key = Data(repeating: 3, count: 32).base64URL
    let data = Data("""
    {"offerId":"example","accountId":"synthetic","accountDisplayName":"Sample",
     "publicUrl":"\(address)","publicKeyEd25519":"\(key)","credentialKind":"\(kind)",
     "manages":\(manages),"label":"Example","allowedProjects":[],"allowedOperations":[],
     "expiresAt":"2099-01-01T00:00:00Z"}
    """.utf8)
    return try JSONDecoder().decode(PairingOffer.self, from: data)
}

@Test func publisherOrRestrictedDeviceCannotReachExchange() throws {
    let endpoint = try PairingInvitation(link).endpoint
    for (manages, kind) in [(false, "publisher"), (true, "publisher"), (false, "owner_device")] {
        let offer = try syntheticOffer(manages: manages, kind: kind)
        #expect(throws: PairingProblem.agent) { try offer.validate(at: endpoint) }
    }
    let valid = try syntheticOffer(manages: true, kind: "owner_device")
    try valid.validate(at: endpoint)
    let other = try #require(URL(string: MeatboxRuntime.defaultEndpoint))
    #expect(throws: PairingProblem.changed) { try valid.validate(at: other) }
}

@Test func exchangeCannotDowngradeAccess() throws {
    let offer = try syntheticOffer(manages: true, kind: "owner_device")
    let data = Data("""
    {"accountId":"synthetic","accountDisplayName":"Sample","credentialId":"sample",
     "publicUrl":"\(address)","publicKeyEd25519":"\(offer.publicKeyEd25519)",
     "credentialKind":"owner_device","token":"synthetic","manages":false,"configVersion":1,
     "config":{"accountId":"synthetic","accountDisplayName":"Sample","publicUrl":"\(address)",
     "publicKeyEd25519":"\(offer.publicKeyEd25519)","configVersion":1,"projects":[],
     "aliases":[],"bindings":[],"showRealAfterPreviews":true}}
    """.utf8)
    let pair = try JSONDecoder().decode(PairedAccount.self, from: data)
    #expect(throws: PairingProblem.changed) { try offer.validate(pair) }
}
