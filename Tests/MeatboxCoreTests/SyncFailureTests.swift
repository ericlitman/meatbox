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
    #expect(SyncFailure(InboxError.serverUpdateRequired, endpoint: endpoint) ==
        .serverUpdateRequired)
    #expect(SyncFailure(InboxError.rejected(500, "server"), endpoint: endpoint) == .other)
    #expect(SyncFailure(URLError(.timedOut), endpoint: nil) == .other)
    #expect(SyncFailure.serverUpdateRequired.title == "Server update required")
    #expect(SyncFailure.serverUpdateRequired.recovery ==
        "Update your Meatbox server, then try again. " +
        "If it’s already current, check the server address.")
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

@Test func missingIdentityRouteRequestsServerUpdate() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let response = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n"
    let server = try StubServer(responding: response, interceptIdentity: false)
    let endpoint = try await server.start()
    let transport = try pairedTransport(endpoint, root: root,
                                        credentials: InMemoryCredentialStore())
    do {
        _ = try await transport.snapshot()
        Issue.record("expected serverUpdateRequired")
    } catch {
        #expect(error as? InboxError == .serverUpdateRequired)
        #expect(SyncFailure(error, endpoint: endpoint) == .serverUpdateRequired)
    }
    let received = server.received.withLock { $0 }
    #expect(received.count == 1)
    let raw = try #require(received.first.flatMap { String(bytes: $0, encoding: .utf8) })
    #expect(raw.hasPrefix("POST /v1/identity HTTP/1.1\r\n"))
    #expect(!raw.lowercased().contains("\r\nauthorization:"))
}

@Test func nonIdentityNotFoundStaysRejected() async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let response = """
    HTTP/1.1 404 Not Found\r
    Content-Length: 0\r
    X-Meatbox-Account-Id: synthetic\r
    \r\n
    """
    let server = try StubServer(responding: response)
    let endpoint = try await server.start()
    let transport = try pairedTransport(endpoint, root: root,
                                        credentials: InMemoryCredentialStore())
    do {
        _ = try await transport.snapshot()
        Issue.record("expected rejected 404")
    } catch {
        #expect(error as? InboxError == .rejected(404, "http_error"))
        #expect(SyncFailure(error, endpoint: endpoint) == .other)
    }
    let received = server.received.withLock { $0 }
    #expect(received.count == 1)
    let raw = try #require(received.first.flatMap { String(bytes: $0, encoding: .utf8) })
    #expect(raw.hasPrefix("GET /v1/sync/snapshot HTTP/1.1\r\n"))
}

@Test func serverUpdateRequiredKeepsQueuedSubmission() async throws {
    let request = try mixedRequests()[1]
    let server = ReplayTransport(snapshot([request]), drops: 0)
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let engine = try SyncEngine(account: account, transport: server)
    try await engine.synchronize()
    try await InboxActionController(engine: engine).answer(.respond("offline"), for: request)
    await server.onNextSubmit { throw InboxError.serverUpdateRequired }
    await #expect(throws: InboxError.serverUpdateRequired) { try await engine.synchronize() }
    let failed = try await engine.inboxState()
    #expect(failed.failure == .serverUpdateRequired)
    #expect(failed.cache.journal.count == 1)
    #expect(failed.cache.conflicts.isEmpty)
    #expect(SyncEngine.permanentRejection(InboxError.serverUpdateRequired) == nil)
    try await engine.synchronize()
    let recovered = try await engine.inboxState()
    #expect(recovered.failure == nil)
    #expect(recovered.cache.journal.isEmpty)
}

@Test(arguments: [
    InboxError.wrongAccount, .cursorExpired, .invalidCursor, .serverUpdateRequired,
    .conflict("stale_revision", 2, nil), .rejected(401, "unauthorized"),
    .rejected(500, "http_error"), .invalidAction("Request unavailable"),
    .preflight([ContractCompatibility.invalidAnswer]), .invalidMedia,
]) func inboxErrorsReadAsSentences(_ error: InboxError) throws {
    let text = try #require(error.errorDescription)
    #expect(text.hasText && !text.contains("_"))
    #expect(error.localizedDescription == text)
}
