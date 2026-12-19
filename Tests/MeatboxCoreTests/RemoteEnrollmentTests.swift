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

@Test func claimRetryReusesItsStagedOwnerAndRespectsPins() async throws {
    let server = Curve25519.Signing.PrivateKey()
    let key = Curve25519.Signing.PrivateKey().rawRepresentation
    let url = try #require(URL(string: "https://node.example:7443"))
    let account = try AccountId("acct_sample")
    func enrollment(_ proposal: String) throws -> RemoteEnrollment {
        let claim = try RemoteEnrollment.Claim(
            accountId: account, publicKeyEd25519: server.publicKey.rawRepresentation.base64URL,
            publicUrl: url, installationId: "install", proposalId: proposal,
            claimPublicKey: RemoteEnrollment.publicKey(key), expiresAt: 123_456_789
        )
        return RemoteEnrollment(claim: claim, signature: "", code: "", service: "")
    }
    let first = try enrollment("first").owner(reusing: nil)
    let staged = SyncedEnrollment(
        account: ServerAccount(id: account, name: "", endpoint: url, key: "key"),
        credentialId: first.credential, token: first.token, migrationSeq: 0
    )
    let retry = try enrollment("first").owner(reusing: staged)
    #expect(retry.credential == first.credential && retry.token == first.token)
    let next = try enrollment("second").owner(reusing: staged)
    #expect(next.credential != first.credential && next.token != first.token)
    let pinned = ServerAccount(id: account, name: "", endpoint: url,
                               key: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
                                   .base64URL)
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    await #expect(throws: PairingProblem.changed) {
        try await enrollment("first").complete(installation: "install", key: key, endpoint: url,
                                               enrollment: OwnerEnrollment(root: root),
                                               saved: [pinned])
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

@Test func enrollmentKeychainGroupSkipsSimulatorAndInvalidValues() {
    struct Case {
        let raw: Any?
        let simulator: Bool
        let expected: String?
    }
    let cases = [
        Case(raw: "SIMTEAM123.com.meatbox.enrollment", simulator: true, expected: nil),
        Case(raw: "TEAM123456.com.meatbox.enrollment", simulator: false,
             expected: "TEAM123456.com.meatbox.enrollment"),
        Case(raw: "$(AppIdentifierPrefix)com.meatbox.enrollment", simulator: false, expected: nil),
        Case(raw: "com.meatbox.enrollment", simulator: false, expected: nil),
        Case(raw: nil, simulator: false, expected: nil),
    ]
    for entry in cases {
        let actual = EnrollmentKeychain.resolvedGroup(entry.raw, simulator: entry.simulator)
        #expect(actual == entry.expected)
    }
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
