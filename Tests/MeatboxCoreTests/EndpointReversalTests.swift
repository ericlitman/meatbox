import CryptoKit
import Foundation
@testable import MeatboxCore
import os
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

@Test(arguments: [false, true])
func migrationChecksAuthenticatedAccessThroughTheTarget(authorized: Bool) async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let current = OSAllocatedUnfairLock(initialState: "")
    let committed = OSAllocatedUnfairLock(initialState: false)
    let key = serverSigningKey.publicKey.rawRepresentation.base64URL
    let respond: @Sendable (String, Data) -> String? = { line, _ in
        let session = """
        {"accountId":"synthetic","accountDisplayName":"Example","credentialId":"device",
        "publicKeyEd25519":"\(key)","publicUrl":"\(current.withLock { $0 })","migrationSeq":0,
        "credentialKind":"owner_device","label":"Mac","allowAllProjects":true,
        "allowedProjectIds":[],"allowedOperations":["*"],"configVersion":1,
        "serverTime":"2026-01-01T00:00:00Z"}
        """
        let (status, body): (String, String)
        if line.hasPrefix("GET /v1/session ") {
            (status, body) = ("200 OK", session)
        } else if line.hasPrefix("GET /moved/v1/session ") {
            (status, body) = authorized ? ("200 OK", session)
                : ("401 Unauthorized", #"{"code":"unauthorized"}"#)
        } else if line.hasPrefix("POST /v1/endpoint-migration ") {
            committed.withLock { $0 = true }
            (status, body) = ("409 Conflict", #"{"code":"stale_endpoint"}"#)
        } else {
            return nil
        }
        return "HTTP/1.1 \(status)\r\nX-Meatbox-Account-Id: synthetic\r\nConnection: close\r\n"
            + "Content-Length: \(body.utf8.count)\r\n\r\n" + body
    }
    let server = try RoutingServer(advertising: { _ in current.withLock { $0 } },
                                   respond: respond)
    defer { withExtendedLifetime(server) {} }
    let endpoint = try await server.start()
    current.withLock { $0 = endpoint.absoluteString }
    let account = try AccountDirectory(root: root, accountId: AccountId("synthetic"))
    let credentials = InMemoryCredentialStore()
    credentials.setToken("mbx_owner_device_device.synthetic", for: account.accountId)
    let transport = try HTTPInboxTransport(endpoint: endpoint, account: account,
                                           publicKeyEd25519: key, credentials: credentials)
    let rejection = authorized ? InboxError.rejected(409, "stale_endpoint")
        : InboxError.rejected(401, "unauthorized")
    await #expect(throws: rejection) {
        try await transport.migrate(to: endpoint.appending(path: "moved"))
    }
    #expect(committed.withLock { $0 } == authorized)
}
