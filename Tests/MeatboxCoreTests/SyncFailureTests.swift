import Foundation
@testable import MeatboxCore
import Testing

@Test func syncFailureIdentifiesRecovery() throws {
    let endpoint = try #require(URL(string: "https://meatbox.invalid:7420/v1"))
    #expect(SyncFailure(URLError(.notConnectedToInternet), endpoint: endpoint) == .noNetwork)
    #expect(SyncFailure(URLError(.cannotConnectToHost), endpoint: endpoint) ==
        .serverUnreachable(host: "meatbox.invalid:7420"))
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
