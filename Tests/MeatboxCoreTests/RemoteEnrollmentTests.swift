import CryptoKit
import Foundation
@testable import MeatboxCore
import Testing

@Test func claimSignatureBindsServerInstallationAndOwnerKey() throws {
    let server = Curve25519.Signing.PrivateKey()
    let device = Curve25519.Signing.PrivateKey()
    let url = try #require(URL(string: "https://node.example:7443"))
    let key = device.rawRepresentation
    let claim = try RemoteEnrollment.Claim(
        accountId: AccountId("acct_sample"),
        publicKeyEd25519: server.publicKey.rawRepresentation.base64URL,
        publicUrl: url, installationId: "install", proposalId: "nonce",
        claimPublicKey: RemoteEnrollment.publicKey(key), expiresAt: 123_456_789
    )
    let text = [
        "meatbox-bootstrap-v1", "acct_sample", server.publicKey.rawRepresentation.base64URL,
        url.absoluteString, "install", "nonce", device.publicKey.rawRepresentation.base64URL,
        "123456789",
    ].joined(separator: "\n")
    let signature = try server.signature(for: Data(text.utf8)).base64URL
    let code = PairRequestCode.comparison(text)
    #expect(code.count == 8)
    let enrollment = RemoteEnrollment(claim: claim, signature: signature, code: code, service: "")
    try enrollment.validate(installation: "install", key: key, endpoint: url)
    #expect(throws: PairingProblem.changed) {
        try enrollment.validate(installation: "other", key: key, endpoint: url)
    }
    #expect(throws: PairingProblem.changed) {
        try enrollment.validate(installation: "install", key: server.rawRepresentation,
                                endpoint: url)
    }
    #expect(throws: PairingProblem.changed) {
        try enrollment.validate(installation: "install", key: key,
                                endpoint: url.appending(path: "x"))
    }
}

@Test func identityChallengeRejectsReplayAndPublisherCodeBindsAuthority() throws {
    let server = Curve25519.Signing.PrivateKey()
    let url = try #require(URL(string: "https://node.example:7443"))
    let nonce = Data(repeating: 1, count: 32).base64URL
    let key = server.publicKey.rawRepresentation.base64URL
    let message = ["meatbox-identity-v1", "acct", key, url.absoluteString, nonce]
        .joined(separator: "\n")
    let proof = try ServerIdentity(
        accountId: AccountId("acct"), accountDisplayName: "Server", publicUrl: url,
        publicKeyEd25519: key, challenge: nonce,
        signature: server.signature(for: Data(message.utf8)).base64URL
    )
    let owner = try proof.verify(nonce, at: url)
    #expect(throws: PairingProblem.changed) {
        try proof.verify(Data(repeating: 2, count: 32).base64URL, at: url)
    }
    let codes = ["publisher", "workflow_publisher"].flatMap { purpose in
        ["one", "two"].map { host in
            PairRequestCode.derive(requestId: "pair", account: owner, credentialId: "cred",
                                   tokenHash: "digest", purpose: purpose, environment: host)
        }
    }
    #expect(Set(codes).count == 4)
}

#if os(macOS)
    @Test func inspectAllProviderInstancesBeforeInstalling() throws {
        func provider(_ kind: String, _ runnable: Bool) -> JSONValue {
            .object([
                "driverKind": .string(kind), "providerInstanceId": .string(kind + "-id"),
                "canRunChildTask": .bool(runnable), "constraints": .array([]),
                "models": .array([.object(["id": .string("model")])]),
            ])
        }
        for kind in ["muse", "pi", "codex"] {
            let result = try HostProviders(.object([
                "runtimeMode": .string("full-access"), "providers": .array([
                    provider(kind, false), provider(kind, true),
                ]),
            ]))
            #expect(result.runnable.count == 1)
            #expect((result.publisher != nil) == (kind != "codex"))
        }
        #expect(throws: T3Error.denied) {
            try HostProviders(.object(["runtimeMode": .string("approval-required")]))
        }
    }
#endif
