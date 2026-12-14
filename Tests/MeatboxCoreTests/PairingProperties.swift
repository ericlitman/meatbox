import CryptoKit
import Foundation
@testable import MeatboxCore
import os
import Testing

private struct PairingServer {
    let id: AccountId
    let key: String

    func reply(_ status: String, _ body: some Encodable, headers: String = "") throws -> String {
        let data = try JSONEncoder().encode(body)
        return "HTTP/1.1 \(status)\r\nContent-Length: \(data.count)\r\n"
            + "X-Meatbox-Account-Id: \(id.stringValue)\r\n\(headers)\r\n"
            + (String(bytes: data, encoding: .utf8) ?? "")
    }

    func session(headers: String = "") throws -> String {
        try reply("200 OK", JSONValue.object([
            "accountId": .string(id.stringValue), "accountDisplayName": .string("Synthetic"),
            "publicUrl": .string("https://paired.example.invalid"),
            "publicKeyEd25519": .string(key), "credentialId": .string("credential"),
            "credentialKind": .string("device"), "label": .string("Phone"),
            "allowAllProjects": .bool(true), "allowedProjectIds": .array([]),
            "allowedOperations": .array([]), "configVersion": .number(1),
            "serverTime": .string("2026-06-10T12:00:00Z"),
        ]), headers: headers)
    }
}

@MainActor private func seededAccount(
    _ requests: [DecisionRequest], root: URL, endpoint: URL, key: String
) async throws -> (AccountSessionManager, InMemoryCredentialStore) {
    let id = requests[0].authority.recipientId
    let account = AccountDirectory(root: root, accountId: id)
    let hash = SHA256.hash(data: Data("old-token".utf8)).hex
    let seed = try SyncEngine(account: account,
                              transport: ReplayTransport(snapshot(requests), token: hash))
    try await seed.synchronize()
    seed.drafts.close()
    let live = AccountDirectory(root: root, accountId: id)
    try live.write(JSONValue.object([
        "url": .string(endpoint.absoluteString), "sequence": .number(3),
        "publicKeyEd25519": .string(key),
    ]), to: live.directory.appending(component: "endpoint.json"))
    let credentials = InMemoryCredentialStore()
    credentials.setToken("old-token", for: id)
    let sessions = AccountSessionManager(root: root, credentials: credentials)
    try await sessions.activate(id, endpoint: endpoint, key: key)
    return (sessions, credentials)
}

@MainActor @Test func failedSnapshotProbeKeepsLiveAccount() async throws {
    let requests = try mixedRequests()
    let id = requests[0].authority.recipientId
    let key = Data(repeating: 9, count: 32).base64URL
    let stub = PairingServer(id: id, key: key)
    let failures: [String?] = ["403 Forbidden", "500 Error", nil]
    for failure in failures {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try StubServer { line in
            if line.contains("/v1/session") {
                return try? stub.session()
            }
            return failure.flatMap { try? stub.reply($0, JSONValue.object([:])) }
        }
        let endpoint = try await server.start()
        let (sessions, credentials) = try await seededAccount(requests, root: root,
                                                              endpoint: endpoint, key: key)
        let live = AccountDirectory(root: root, accountId: id)
        let files = ["endpoint.json", "inbox.json"].map { live.directory.appending(component: $0) }
        let before = try files.map { try Data(contentsOf: $0) }
        let label = failure ?? "dropped"
        await #expect(throws: (any Error).self, "\(label)") {
            try await sessions.prepare(id, endpoint: endpoint, key: key, token: "new-token")
        }
        let paths = server.received.withLock { $0 }.map {
            (String(bytes: $0, encoding: .utf8) ?? "").prefix { $0 != "\r" }
        }
        #expect(paths.count >= 2 && paths[0].contains("/v1/session"), "\(label)")
        #expect(paths.dropFirst().allSatisfy { $0.contains("/v1/sync/snapshot") }, "\(label)")
        #expect(credentials.token(for: id) == "old-token", "\(label)")
        #expect(try files.map { try Data(contentsOf: $0) } == before, "\(label)")
        #expect(sessions.inbox?.cache.requests.count == requests.count, "\(label)")
        try sessions.close()
    }
}

@MainActor @Test func commitRefusesEndpointMovedDuringProbe() async throws {
    let requests = try mixedRequests()
    let id = requests[0].authority.recipientId
    let key = Data(repeating: 9, count: 32).base64URL
    let stub = PairingServer(id: id, key: key)
    for moved in [true, false] {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let live = AccountDirectory(root: root, accountId: id)
        let record = live.directory.appending(component: "endpoint.json")
        let server = try StubServer { line in
            if line.contains("/v1/session") {
                if moved {
                    try? live.write(JSONValue.object([
                        "url": .string("https://moved.example.invalid"), "sequence": .number(4),
                        "publicKeyEd25519": .string(key),
                    ]), to: record)
                }
                return try? stub.session()
            }
            if line.contains("/v1/sync/snapshot") {
                return try? stub.reply("200 OK", snapshot([]))
            }
            return try? stub.reply("200 OK", SyncPage(cursor: 1, hasMore: false,
                                                      configVersion: 1, changes: []))
        }
        let endpoint = try await server.start()
        let (sessions, credentials) = try await seededAccount(requests, root: root,
                                                              endpoint: endpoint, key: key)
        let cached = try Data(contentsOf: live.directory.appending(component: "inbox.json"))
        let prepared = try await sessions.prepare(id, endpoint: endpoint, key: key,
                                                  token: "new-token")
        var adopted = false
        do {
            try await sessions.commit(prepared, endpoint: endpoint, key: key) { adopted = true }
            #expect(!moved)
            #expect(credentials.token(for: id) == "new-token")
            #expect(sessions.inbox?.cache.requests.isEmpty == true)
        } catch InboxError.invalidAction("endpoint moved") {
            #expect(moved)
            #expect(credentials.token(for: id) == "old-token")
            let after = try Data(contentsOf: live.directory.appending(component: "inbox.json"))
            #expect(after == cached)
            #expect(sessions.inbox == nil)
        }
        #expect(adopted == !moved)
        try sessions.close()
    }
}

private struct MovedServers {
    let origin: StubServer
    let target: StubServer
    let endpoint: URL
    let moved: URL

    var calls: Int {
        origin.received.withLock(\.count) + target.received.withLock(\.count)
    }
}

private func movedServers(
    _ stub: PairingServer, signer: Curve25519.Signing.PrivateKey, requests: [DecisionRequest]
) async throws -> MovedServers {
    let target = try StubServer { line in
        line.contains("/v1/sync/snapshot") ? try? stub.reply("200 OK", snapshot(requests)) : nil
    }
    let moved = try await target.start()
    let header = OSAllocatedUnfairLock(initialState: "")
    let origin = try StubServer { line in
        if line.contains("/v1/session") {
            return try? stub.session(headers: header.withLock { $0 })
        }
        return try? stub.reply("500 Error", JSONValue.object([:]))
    }
    let endpoint = try await origin.start()
    let stamp = ISO8601DateFormatter()
    let move = try EndpointMigration(
        accountId: stub.id, fromEndpoint: EndpointMigration.normalized(endpoint).absoluteString,
        toEndpoint: moved.absoluteString, issuedAt: stamp.string(from: Date()),
        expiresAt: stamp.string(from: Date().addingTimeInterval(600)), seq: 4
    )
    let body = try Data(JSONValue(encoding: move).canonicalJSON().utf8)
    let signature = try signer.signature(for: Data("meatbox-endpoint-migration-v1\n".utf8) + body)
    header.withLock {
        $0 = "X-Meatbox-Endpoint-Moved: \(body.base64URL).\(signature.base64URL)\r\n"
    }
    return MovedServers(origin: origin, target: target, endpoint: endpoint, moved: moved)
}

@MainActor @Test func commitInstallsVerifiedMoveOfflineAndRollsBackEveryFile() async throws {
    let requests = try mixedRequests()
    let id = requests[0].authority.recipientId
    let signer = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 9,
                                                                           count: 32))
    let key = signer.publicKey.rawRepresentation.base64URL
    for adopts in [true, false] {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let servers = try await movedServers(PairingServer(id: id, key: key), signer: signer,
                                             requests: requests)
        let endpoint = servers.endpoint
        let (sessions, credentials) = try await seededAccount(requests, root: root,
                                                              endpoint: endpoint, key: key)
        let live = AccountDirectory(root: root, accountId: id)
        let files = ["endpoint.json", "inbox.json"].map { live.directory.appending(component: $0) }
        let before = try files.map { try Data(contentsOf: $0) }
        let prepared = try await sessions.prepare(id, endpoint: endpoint, key: key,
                                                  token: "new-token")
        #expect(try files.map { try Data(contentsOf: $0) } == before)
        let calls = servers.calls
        let label = "adopts \(adopts)"
        do {
            try await sessions.commit(prepared, endpoint: endpoint, key: key) {
                guard adopts else { throw CancellationError() }
            }
            #expect(adopts, "\(label)")
            #expect(credentials.token(for: id) == "new-token")
            let current = try #require(sessions.transport)
            #expect(try await current.endpoint == EndpointMigration.normalized(servers.moved))
            #expect(sessions.inbox?.cache.requests.count == requests.count)
        } catch is CancellationError {
            #expect(!adopts, "\(label)")
            #expect(credentials.token(for: id) == "old-token")
            #expect(try files.map { try Data(contentsOf: $0) } == before)
            #expect(sessions.inbox == nil)
        }
        #expect(servers.calls == calls, "\(label)")
        try sessions.close()
    }
}
