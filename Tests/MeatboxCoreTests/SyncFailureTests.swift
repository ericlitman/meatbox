import Foundation
@testable import MeatboxCore
import Testing

@Test func syncFailureIdentifiesRecovery() throws {
    let endpoint = try #require(URL(string: "https://meatbox.invalid:7420/v1"))
    #expect(SyncFailure(URLError(.notConnectedToInternet), endpoint: endpoint) == .noNetwork)
    #expect(SyncFailure(URLError(.cannotConnectToHost), endpoint: endpoint) ==
        .serverUnreachable(host: "meatbox.invalid:7420/v1"))
    #expect(SyncFailure(URLError(.userAuthenticationRequired), endpoint: endpoint) == .unauthorized)
    #expect(SyncFailure(InboxError.rejected(401, "revoked"), endpoint: endpoint) == .unauthorized)
    #expect(SyncFailure(InboxError.rejected(500, "server"), endpoint: endpoint) == .other)
    #expect(SyncFailure(URLError(.timedOut), endpoint: nil) == .other)
}

@MainActor @Test func refreshPreservesCachedRowsAndClearsFailureOnRecovery() async throws {
    let request = try mixedRequests()[0]
    let server = ReplayTransport(snapshot([request]))
    let account = AccountDirectory(root: testDirectory(), accountId: request.authority.recipientId)
    defer { try? FileManager.default.removeItem(at: account.directory) }
    let store = try InboxStore(engine: SyncEngine(account: account, transport: server))
    try await store.refresh()
    let lastRefresh = store.lastRefresh
    await server.onNextChanges { throw InboxError.rejected(401, "revoked") }
    await #expect(throws: InboxError.self) { try await store.refresh() }
    #expect(store.failure == .unauthorized)
    #expect(store.freshness == .stale)
    #expect(store.lastRefresh == lastRefresh)
    #expect(store.cache.requests[request.identity.requestId] == request)
    try await store.refresh()
    #expect(store.failure == nil)
    #expect(store.freshness == .live)
}

@Test func revokedTokenWithoutAccountHeaderIsUnauthorized() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let response = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n"
    let server = try StubServer(responding: response)
    let transport = try await pairedTransport(server.start(), root: root,
                                              credentials: InMemoryCredentialStore())
    do {
        _ = try await transport.snapshot()
        Issue.record("expected rejection")
    } catch {
        #expect(SyncFailure(error, endpoint: nil) == .unauthorized)
        #expect(error as? InboxError == .rejected(401, "unauthorized"))
    }
}

@MainActor @Test func refreshingReportsOnlyARefreshInFlight() async throws {
    let request = try mixedRequests()[0]
    let server = ReplayTransport(snapshot([request]))
    let account = AccountDirectory(root: testDirectory(), accountId: request.authority.recipientId)
    defer { try? FileManager.default.removeItem(at: account.directory) }
    let store = try InboxStore(engine: SyncEngine(account: account, transport: server))
    #expect(!store.refreshing)
    try await store.refresh()
    #expect(!store.refreshing)
    await server.onNextChanges {
        guard await store.refreshing else { throw InboxError.invalidMedia }
    }
    try await store.refresh()
    #expect(!store.refreshing)
}
