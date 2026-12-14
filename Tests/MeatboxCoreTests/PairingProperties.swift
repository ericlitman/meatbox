import CryptoKit
import Foundation
@testable import MeatboxCore
import Testing

private struct PairingServer {
    let id: AccountId
    let key: String

    func reply(_ status: String, _ body: some Encodable) throws -> String {
        let data = try JSONEncoder().encode(body)
        return "HTTP/1.1 \(status)\r\nContent-Length: \(data.count)\r\n"
            + "X-Meatbox-Account-Id: \(id.stringValue)\r\n\r\n"
            + (String(bytes: data, encoding: .utf8) ?? "")
    }

    func session() throws -> String {
        try reply("200 OK", JSONValue.object([
            "accountId": .string(id.stringValue), "accountDisplayName": .string("Synthetic"),
            "publicUrl": .string("https://paired.example.invalid"),
            "publicKeyEd25519": .string(key), "credentialId": .string("credential"),
            "credentialKind": .string("device"), "label": .string("Phone"),
            "allowAllProjects": .bool(true), "allowedProjectIds": .array([]),
            "allowedOperations": .array([]), "configVersion": .number(1),
            "serverTime": .string("2026-06-10T12:00:00Z"),
        ]))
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
