import CryptoKit
import Foundation
@testable import MeatboxCore
import os
import Testing

private func writeDestination(
    _ url: String, key: String, token: String, in account: AccountDirectory
) throws {
    try account.write(JSONValue.object([
        "url": .string(url), "sequence": .number(5), "publicKeyEd25519": .string(key),
    ]), to: account.endpointFile(for: token))
}

@MainActor private func recognized(
    _ hosts: [(String, String)], credentials: InMemoryCredentialStore, root: URL
) async throws -> [Bool] {
    let id = try AccountId("synthetic")
    let sessions = AccountSessionManager(root: root, credentials: credentials,
                                         replaced: InMemoryCredentialStore())
    let saved = try #require(URL(string: "https://paired.example.invalid"))
    var results: [Bool] = []
    for (host, key) in hosts {
        try await results.append(sessions.recognizes(#require(URL(string: host)), for: id,
                                                     saved: saved, key: key))
    }
    return results
}

@MainActor @Test func recognizesSavedAndCurrentTokensEndpoint() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let id = try AccountId("synthetic")
    let account = AccountDirectory(root: root, accountId: id)
    let key = Data(repeating: 1, count: 32).base64URL
    let other = Data(repeating: 2, count: 32).base64URL
    try writeDestination("https://moved.example.invalid", key: key, token: "token", in: account)
    try writeDestination("https://elsewhere.example.invalid", key: key, token: "other-token",
                         in: account)
    let credentials = InMemoryCredentialStore()
    credentials.setToken("token", for: id)
    let results = try await recognized([
        ("https://paired.example.invalid", key),
        ("https://MOVED.example.invalid:443/", key),
        ("https://moved.example.invalid", other),
        ("https://paired.example.invalid/", other),
        ("https://elsewhere.example.invalid", key),
    ], credentials: credentials, root: root)
    #expect(results == [true, true, false, true, false])
}

@MainActor @Test func recognizesSavedEndpointWithoutToken() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = try AccountDirectory(root: root, accountId: AccountId("synthetic"))
    let key = Data(repeating: 1, count: 32).base64URL
    try writeDestination("https://moved.example.invalid", key: key, token: "token", in: account)
    let results = try await recognized([
        ("https://paired.example.invalid", key),
        ("https://moved.example.invalid", key),
    ], credentials: InMemoryCredentialStore(), root: root)
    #expect(results == [true, false])
}

@MainActor @Test func firstPairingCreatesAccountDirectory() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let id = try AccountId("synthetic")
    let key = Data(repeating: 1, count: 32).base64URL
    let account = AccountDirectory(root: root, accountId: id)
    #expect(!FileManager.default.fileExists(atPath: account.directory.path))
    let credentials = InMemoryCredentialStore()
    let paired = try #require(URL(string: "https://paired.example.invalid"))
    try HTTPInboxTransport.authorize("token", at: paired, key: key, account: account,
                                     credentials: credentials)
    #expect(credentials.token(for: id) == "token")
    let sessions = AccountSessionManager(root: root, credentials: credentials,
                                         replaced: InMemoryCredentialStore())
    let saved = try #require(URL(string: "https://saved.example.invalid"))
    try await sessions.activate(id, endpoint: saved, key: key)
    #expect(await sessions.transport?.endpoint.absoluteString == paired.absoluteString)
    try sessions.close()
}

private struct Refused: Error {}

private final class OldTokenStore: CredentialStore {
    func token(for _: AccountId) -> String? {
        "old-token"
    }

    func setToken(_: String?, for _: AccountId) throws {
        throw Refused()
    }
}

@Test func authorizeLeavesInboxAndDraftsUntouched() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let requests = try mixedRequests()
    let request = requests[0]
    let id = request.authority.recipientId
    let account = AccountDirectory(root: root, accountId: id)
    let hash = SHA256.hash(data: Data("old-token".utf8)).hex
    let seed = try SyncEngine(account: account,
                              transport: ReplayTransport(snapshot(requests), token: hash))
    try await seed.synchronize()
    var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    draft.generalNote = "Saved"
    try seed.drafts.edit(draft)
    let files = [
        account.directory.appending(component: "inbox.json"),
        account.draft(request.identity.requestId, revision: request.revision.revision),
    ]
    let before = try files.map { try Data(contentsOf: $0) }
    let credentials = OldTokenStore()
    let paired = try #require(URL(string: "https://paired.example.invalid"))
    #expect(throws: Refused.self) {
        try HTTPInboxTransport.authorize("new-token", at: paired,
                                         key: Data(repeating: 1, count: 32).base64URL,
                                         account: account, credentials: credentials)
    }
    #expect(credentials.token(for: id) == "old-token")
    #expect(try files.map { try Data(contentsOf: $0) } == before)
    seed.drafts.close()
}

@Test func shortCodesUseOnlyTheServersCrockfordAlphabet() throws {
    for character in "0123456789ABCDEFGHJKMNPQRSTVWXYZ" {
        let code = String(repeating: String(character), count: 8)
        let grouped = code.prefix(2) + " -" + code.suffix(6)
        let parsed = try PairingInvitation(
            grouped.lowercased(),
            server: MeatboxRuntime.defaultEndpoint
        )
        #expect(parsed.code == .shortCode(code))
    }
    for malformed in ["ABCD-12IL", "0000-OOUU", "000-000", "ABCDEFGH9"] {
        #expect(throws: PairingProblem.invalid) {
            try PairingInvitation(malformed, server: MeatboxRuntime.defaultEndpoint)
        }
    }
}

private func pushServer(
    status: OSAllocatedUnfairLock<Int>, deletes: OSAllocatedUnfairLock<Int>
) throws -> RoutingServer {
    try RoutingServer { line in
        guard line.hasPrefix("DELETE /v1/devices/push ") else { return nil }
        deletes.withLock { $0 += 1 }
        return "HTTP/1.1 \(status.withLock { $0 }) Status\r\nContent-Length: 0\r\n"
            + "X-Meatbox-Account-Id: synthetic\r\n\r\n"
    }
}

@MainActor @Test func repairingKeepsTheReplacedTokenUntilItsPushIsRetired() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let status = OSAllocatedUnfairLock(initialState: 503)
    let deletes = OSAllocatedUnfairLock(initialState: 0)
    let server = try pushServer(status: status, deletes: deletes)
    let endpoint = try await server.start()
    let id = try AccountId("synthetic")
    let key = Data(repeating: 9, count: 32).base64URL
    let credentials = InMemoryCredentialStore()
    let replaced = InMemoryCredentialStore()
    let sessions = AccountSessionManager(root: root, credentials: credentials,
                                         replaced: replaced)
    try await sessions.authorize("old-token", for: id, at: endpoint, key: key)
    #expect(deletes.withLock { $0 } == 0)
    try await sessions.authorize("new-token", for: id, at: endpoint, key: key)
    #expect(deletes.withLock { $0 } == 1)
    #expect(credentials.token(for: id) == "new-token")
    #expect(replaced.token(for: id) == "old-token")
    status.withLock { $0 = 204 }
    await sessions.retireReplaced(id, endpoint: endpoint, key: key)
    #expect(deletes.withLock { $0 } == 2)
    #expect(replaced.token(for: id) == nil)
}

@MainActor @Test func failedRepairLeavesTheConnectedPushRegistration() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let deletes = OSAllocatedUnfairLock(initialState: 0)
    let server = try pushServer(status: OSAllocatedUnfairLock(initialState: 204),
                                deletes: deletes)
    let endpoint = try await server.start()
    let id = try AccountId("synthetic")
    let replaced = InMemoryCredentialStore()
    let sessions = AccountSessionManager(root: root, credentials: OldTokenStore(),
                                         replaced: replaced)
    await #expect(throws: Refused.self) {
        try await sessions.authorize("new-token", for: id, at: endpoint,
                                     key: Data(repeating: 9, count: 32).base64URL)
    }
    #expect(deletes.withLock { $0 } == 0)
    #expect(replaced.token(for: id) == nil)
}
