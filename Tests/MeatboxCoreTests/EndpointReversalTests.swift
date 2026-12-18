import CryptoKit
import Foundation
@testable import MeatboxCore
import Testing

@Test func signedReversalVerifiesLoopbackIdentity() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try RoutingServer { _ in nil }
    defer { withExtendedLifetime(server) {} }
    let local = try await server.start()
    let remote = try #require(URL(string: "https://public.example.invalid"))
    let id = try AccountId("synthetic")
    let account = AccountDirectory(root: root, accountId: id)
    let credentials = InMemoryCredentialStore()
    credentials.setToken("owner", for: id)
    let key = serverSigningKey.publicKey.rawRepresentation
    func signed(_ from: URL, _ target: URL, _ sequence: UInt64) throws -> String {
        let move = EndpointMigration(accountId: id, fromEndpoint: from.absoluteString,
                                     toEndpoint: target.absoluteString,
                                     issuedAt: Date().ISO8601Format(),
                                     expiresAt: Date().addingTimeInterval(60).ISO8601Format(),
                                     seq: sequence)
        let body = try Data(JSONValue(encoding: move).canonicalJSON().utf8)
        let signature = try serverSigningKey
            .signature(for: Data("meatbox-endpoint-migration-v1\n".utf8) + body)
        return body.base64URL + "." + signature.base64URL
    }
    let first = try EndpointMigration.verify(signed(local, remote, 1), publicKey: key,
                                             account: id, current: (local, 0), now: Date())
    let transport = try HTTPInboxTransport(endpoint: remote, account: account,
                                           publicKeyEd25519: key.base64URL,
                                           credentials: credentials, migrationSeq: first.seq)
    let unsafe = try #require(URL(string: "http://remote.invalid"))
    let rejected = try signed(remote, unsafe, 2)
    await #expect(throws: ContractError.self) {
        try await transport.follow(rejected, from: (remote, 1))
    }
    try await transport.follow(signed(remote, local, 2), from: (remote, 1))
    #expect(await transport.endpoint == local)
    let restored = try HTTPInboxTransport(endpoint: remote, account: account,
                                          publicKeyEd25519: key.base64URL, credentials: credentials)
    #expect(await restored.migrationSeq == 2)
    #expect(await restored.endpoint == local)
}
