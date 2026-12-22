import CryptoKit
import Foundation
@testable import MeatboxCore
import Network
import os
import TearPBT
import Testing

@Test func endpointMigrationSignatures() throws {
    let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 9, count: 32))
    let account = try AccountId("synthetic")
    let source = "https://origin.example.invalid"
    let endpoint = try #require(URL(string: source + ":443/"))
    let now = try Timestamp("2026-06-10T12:00:00Z").date
    try checkProperty(Gen.int(in: 1 ... 100_000), seed: 14, maxRuns: 12) { context, seed in
        for variant in 0 ... 9 {
            let move = try EndpointMigration(
                accountId: variant == 2 ? AccountId("other") : account,
                fromEndpoint: variant == 3 ? source + "/other" : source,
                toEndpoint: variant == 6 ? "http://next.example.invalid" :
                    "https://next.example.invalid",
                issuedAt: variant == 4 ? "2026-06-10T12:05:01Z" : "2026-06-10T12:05:00Z",
                expiresAt: variant == 5 ? "2026-06-10T12:00:00Z" : "2026-06-10T12:10:00Z",
                seq: UInt64(seed)
            )
            var body = try Data(JSONValue(encoding: move).canonicalJSON().utf8)
            if variant == 8 {
                body.append(32)
            }
            let prefix = variant == 9 ? "" : "meatbox-endpoint-migration-v1\n"
            var signature = try key.signature(for: Data(prefix.utf8) + body)
            if variant == 1 {
                signature[seed % 64] ^= 1
            }
            let header = body.base64URL + "." + signature.base64URL
            let last = UInt64(variant == 7 ? seed : seed - 1)
            let result = try? EndpointMigration.verify(
                header,
                publicKey: key.publicKey.rawRepresentation,
                account: account,
                current: (endpoint, last),
                now: now
            )
            try context.assert((result != nil) == (variant == 0))
        }
    }
}

@Test func endpointTrust() async throws {
    let endpoints = [("http://remote.example.invalid", false),
                     ("https://remote.example.invalid", true), ("http://127.0.0.1:7420", true),
                     ("http://[::1]:7420", true), ("http://localhost:7420", true)]
    for (text, allowed) in endpoints {
        let normalized = try? EndpointMigration.normalized(#require(URL(string: text)))
        #expect((normalized != nil) == allowed, "\(text)")
    }
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = try AccountDirectory(root: root, accountId: AccountId("synthetic"))
    let paired = try #require(URL(string: "https://paired.example.invalid"))
    let previous = Data(repeating: 1, count: 32).base64URL
    let current = Data(repeating: 2, count: 32).base64URL
    let credentials = InMemoryCredentialStore()
    credentials.setToken("token", for: account.accountId)
    try account.write(JSONValue.object([
        "url": .string("https://moved.example.invalid"), "sequence": .number(5),
        "publicKeyEd25519": .string(previous),
    ]), to: account.endpointFile(for: "token"))
    let saved = [(current, paired.absoluteString), (previous, "https://moved.example.invalid")]
    for (key, expected) in saved {
        let transport = try HTTPInboxTransport(endpoint: paired, account: account,
                                               publicKeyEd25519: key, credentials: credentials)
        #expect(await transport.endpoint.absoluteString == expected)
    }
    credentials.setToken("other-token", for: account.accountId)
    let unbound = try HTTPInboxTransport(endpoint: paired, account: account,
                                         publicKeyEd25519: previous, credentials: credentials)
    #expect(await unbound.endpoint.absoluteString == paired.absoluteString)
}

private func writeMovedEndpoint(_ account: AccountDirectory, token: String, key: String) throws {
    try account.write(JSONValue.object([
        "url": .string("https://moved.example.invalid"), "sequence": .number(5),
        "publicKeyEd25519": .string(key),
    ]), to: account.endpointFile(for: token))
}

@MainActor @Test func repairingBindsTokenToItsOwnEndpoint() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let id = try AccountId("synthetic")
    let key = Data(repeating: 2, count: 32).base64URL
    let account = AccountDirectory(root: root, accountId: id)
    try writeMovedEndpoint(account, token: "old-token", key: key)
    let credentials = InMemoryCredentialStore()
    credentials.setToken("old-token", for: id)
    let sessions = AccountSessionManager(root: root, credentials: credentials)
    let paired = try #require(URL(string: "https://paired.example.invalid"))
    try await sessions.activate(id, endpoint: paired, key: key)
    #expect(await sessions.transport?.endpoint.absoluteString == "https://moved.example.invalid")

    try HTTPInboxTransport.authorize("new-token", at: paired, key: key, account: account,
                                     credentials: credentials)
    try await sessions.activate(id, endpoint: paired, key: key)
    #expect(credentials.token(for: id) == "new-token")
    #expect(await sessions.transport?.endpoint.absoluteString == paired.absoluteString)

    credentials.setToken("old-token", for: id)
    try await sessions.activate(id, endpoint: paired, key: key)
    #expect(await sessions.transport?.endpoint.absoluteString == "https://moved.example.invalid")
    try sessions.close()
}

private struct Refused: Error {}

private final class RefusingCredentialStore: CredentialStore {
    func token(for _: AccountId) -> String? {
        "old-token"
    }

    func setToken(_: String?, for _: AccountId) throws {
        throw Refused()
    }
}

@MainActor @Test func refusedTokenWriteChangesNothing() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let id = try AccountId("synthetic")
    let key = Data(repeating: 2, count: 32).base64URL
    let credentials = RefusingCredentialStore()
    let sessions = AccountSessionManager(root: root, credentials: credentials)
    let paired = try #require(URL(string: "https://paired.example.invalid"))
    try await sessions.activate(id, endpoint: paired, key: key)
    try sessions.close()
    let account = AccountDirectory(root: root, accountId: id)
    let inbox = account.directory.appending(component: "inbox.json")
    let cached = try Data(contentsOf: inbox)

    #expect(throws: Refused.self) {
        try HTTPInboxTransport.authorize("new-token", at: paired, key: key, account: account,
                                         credentials: credentials)
    }
    #expect(credentials.token(for: id) == "old-token")
    #expect(try Data(contentsOf: inbox) == cached)
}

@Test func unwritableEndpointsBlockTokenChange() throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let id = try AccountId("synthetic")
    let key = Data(repeating: 2, count: 32).base64URL
    let account = AccountDirectory(root: root, accountId: id)
    let endpoints = account.directory.appending(path: "endpoints")
    try FileManager.default.createDirectory(at: endpoints, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: endpoints.path)
    defer {
        try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: endpoints.path)
    }
    let credentials = InMemoryCredentialStore()
    credentials.setToken("old-token", for: id)
    let paired = try #require(URL(string: "https://paired.example.invalid"))

    #expect(throws: (any Error).self) {
        try HTTPInboxTransport.authorize("new-token", at: paired, key: key, account: account,
                                         credentials: credentials)
    }
    #expect(credentials.token(for: id) == "old-token")
}

final class StubServer: Sendable {
    private let listener: NWListener
    let received = OSAllocatedUnfairLock(initialState: [Data]())

    init(responding response: String, interceptIdentity: Bool = true) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let received = received
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receiveRequest(interceptIdentity: interceptIdentity) { data in
                received.withLock { $0.append(data) }
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
    }

    deinit {
        listener.cancel()
    }

    func start() async throws -> URL {
        let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(with: Result { try #require(listener.port) })
                case let .failed(error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: .global())
        }
        return try #require(URL(string: "http://127.0.0.1:\(port.rawValue)"))
    }
}

func pairedTransport(
    _ endpoint: URL,
    root: URL,
    credentials: InMemoryCredentialStore
) throws -> HTTPInboxTransport {
    let account = try AccountDirectory(root: root, accountId: AccountId("synthetic"))
    credentials.setToken("old-token", for: account.accountId)
    return try HTTPInboxTransport(endpoint: endpoint, account: account,
                                  publicKeyEd25519: serverSigningKey.publicKey.rawRepresentation
                                      .base64URL,
                                  credentials: credentials)
}

@Test func rotatedTokenIsNotSent() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try StubServer(responding: "HTTP/1.1 500 Error\r\nContent-Length: 0\r\n\r\n")
    let credentials = InMemoryCredentialStore()
    let transport = try await pairedTransport(server.start(), root: root,
                                              credentials: credentials)
    try credentials.setToken("new-token", for: AccountId("synthetic"))
    do {
        _ = try await transport.snapshot()
        Issue.record("expected rejection")
    } catch URLError.userAuthenticationRequired {}
    let received = server.received.withLock { $0 }
    #expect(received.isEmpty)
}

@Test func aliasedRootsShareRevocation() throws {
    let base = testDirectory()
    defer { try? FileManager.default.removeItem(at: base) }
    let root = base.appending(component: "Root")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let link = base.appending(component: "link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
    let id = try AccountId("synthetic")
    let primary = AccountDirectory(root: root, accountId: id)
    let aliases = [link, base.appending(component: "ROOT")].map {
        AccountDirectory(root: $0, accountId: id)
    }
    try primary.invalidate {}
    for alias in aliases {
        #expect((try? alias.access { true }) == nil, "\(alias.directory.path)")
    }
}

@Test func rangedDownloadChecksServedBytes() async throws {
    let digest = try ContentDigest("sha256:" + String(repeating: "a", count: 64))
    let responses = [("bytes 0-9/100", "abcd"), ("bytes 0-3/2", "abcd"), ("bytes 0-3/x", "abcd")]
    for (served, body) in responses {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try StubServer(responding: """
        HTTP/1.1 206 Partial Content\r
        Content-Range: \(served)\r
        Content-Length: \(body.utf8.count)\r
        X-Meatbox-Account-Id: synthetic\r
        \r
        \(body)
        """)
        let transport = try await pairedTransport(server.start(), root: root,
                                                  credentials: InMemoryCredentialStore())
        let range: ClosedRange<UInt64> = served.hasPrefix("bytes 0-9") ? 0 ... 9 : 0 ... 3
        let file = try? await transport.download(digest, range: range)
        #expect(file == nil, "\(served)")
    }
}

@Test func attachmentsStayInTransportDirectory() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let digest = try ContentDigest("sha256:" + SHA256.hash(data: Data("blob".utf8)).hex)
    let media = try JSONDecoder().decode(PresentMedia.self, from: JSONEncoder().encode(
        JSONValue.object(["digest": .string(digest.stringValue), "byteSize": .number(4)])
    ))
    let server = try StubServer(responding: """
    HTTP/1.1 200 OK\r
    Content-Length: 4\r
    X-Meatbox-Account-Id: synthetic\r
    \r
    blob
    """)
    let endpoint = try await server.start()
    #expect(throws: InboxError.wrongAccount) {
        try AttachmentStore(transport: HTTPInboxTransport(endpoint: endpoint), byteLimit: 1024)
    }
    let transport = try pairedTransport(endpoint, root: root,
                                        credentials: InMemoryCredentialStore())
    let attachments = try AttachmentStore(transport: transport, byteLimit: 1024)
    let file = try await attachments.file(for: media)
    let account = try AccountDirectory(root: root, accountId: AccountId("synthetic"))
    #expect(file.path == account.blob(digest).path)
    try account.invalidate {}
    await #expect(throws: CancellationError.self) { try await attachments.file(for: media) }
}

@Test func newCredentialDropsCachedRows() async throws {
    let requests = try mixedRequests()
    let kept = requests[1]
    let id = kept.identity.requestId
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = kept.authority.recipientId
    let broad = ReplayTransport(snapshot(requests), token: "a")
    let first = try SyncEngine(account: AccountDirectory(root: root, accountId: owner),
                               transport: broad)
    try await first.synchronize()
    try await InboxActionController(engine: first).answer(.respond("offline"), for: kept)
    try await first.mute(ProjectId("quiet"), muted: true)
    try await first.snooze(id, until: .distantFuture)
    first.drafts.close()
    let narrow = ReplayTransport(snapshot([kept]), drops: 0, token: "b")
    let second = try SyncEngine(account: AccountDirectory(root: root, accountId: owner),
                                transport: narrow)
    let (rescoped, freshness) = try await second.current()
    #expect(rescoped.requests.isEmpty && rescoped.cursor == nil && freshness == .unavailable)
    #expect(rescoped.journal.count == 1 && rescoped.muted.count == 1 && rescoped.snoozed[id] != nil)
    try await second.synchronize()
    let synced = try await second.current().0
    let sends = await narrow.sends
    #expect(sends.count == 1 && synced.journal.isEmpty && synced.requests.count == 1)
    #expect(synced.requests[id]?.revision.state == .answered)
    second.drafts.close()
    let reused = try SyncEngine(account: AccountDirectory(root: root, accountId: owner),
                                transport: ReplayTransport(snapshot([kept]), token: "b"))
    #expect(try await reused.current().0.requests.count == 1)
}

@Test func typedFileExportsInsideAccount() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let digest = try ContentDigest("sha256:" + SHA256.hash(data: Data("blob".utf8)).hex)
    let attachment = try JSONDecoder().decode(Attachment.self, from: JSONEncoder().encode(
        JSONValue.object([
            "id": .string("note"), "mediaType": .string("text/plain; charset=utf-8"),
            "label": .string("a/b:c"), "accessibleDescription": .string("Note"),
            "blindSafe": .bool(true),
            "availability": .object([
                "kind": .string("present"), "digest": .string(digest.stringValue),
                "byteSize": .number(4),
            ]),
        ])
    ))
    let server = try StubServer(responding: """
    HTTP/1.1 200 OK\r
    Content-Length: 4\r
    X-Meatbox-Account-Id: synthetic\r
    \r
    blob
    """)
    let transport = try await pairedTransport(server.start(), root: root,
                                              credentials: InMemoryCredentialStore())
    let attachments = try AttachmentStore(transport: transport, byteLimit: 1024)
    let account = try AccountDirectory(root: root, accountId: AccountId("synthetic"))
    let first = try await attachments.typedFile(for: attachment, label: "Sample 1: a/b")
    let again = try await attachments.typedFile(for: attachment, label: "Sample 1: a/b")
    let unnamed = try await attachments.typedFile(for: attachment, label: "  ")
    let folder = account.directory.appending(path: "exports").appending(component: digest
        .stringValue.suffix(64).description)
    #expect(first.path == folder.appending(component: "Sample 1- a-b.txt").path)
    #expect(again == first)
    #expect(unnamed.lastPathComponent == "\(digest.stringValue.suffix(64).prefix(12)).txt")
    #expect(try String(contentsOf: first, encoding: .utf8) == "blob")
    let ids = try [first, account.blob(digest)].map {
        try FileManager.default.attributesOfItem(atPath: $0.path)[.systemFileNumber] as? Int
    }
    #expect(ids[0] != nil && ids[0] == ids[1])
}

@Test func deletingPushNamesTheDeviceAndKeepsGatewayFailuresRetryable() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = try StubServer(responding: "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
    let transport = try await pairedTransport(server.start(), root: root,
                                              credentials: InMemoryCredentialStore())
    await #expect(throws: InboxError.rejected(502, "http_error")) {
        try await transport.deletePush(deviceId: DeviceId("a+b&c"))
    }
    let sent = try #require(server.received.withLock { $0 }.first
        .flatMap { String(bytes: $0, encoding: .utf8) })
    #expect(sent.hasPrefix("DELETE /v1/devices/push?deviceId=a%2Bb%26c HTTP/1.1\r\n"))
}
