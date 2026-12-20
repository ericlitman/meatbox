import Foundation
@testable import MeatboxCore
import Testing

private actor PullGate {
    private var armed = false
    private var pulling = false
    private var entered: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?

    func arm() {
        armed = true
    }

    func pull() async {
        guard armed else { return }
        armed = false
        pulling = true
        entered?.resume()
        entered = nil
        await withCheckedContinuation { release = $0 }
    }

    func waitForPull() async {
        guard !pulling else { return }
        await withCheckedContinuation { entered = $0 }
    }

    func open() {
        release?.resume()
        release = nil
    }
}

private struct GatedTransport: InboxTransport {
    let base: ReplayTransport
    let gate: PullGate
    var accountId: AccountId? {
        base.accountId
    }

    func snapshot() async -> SyncSnapshot {
        await base.snapshot()
    }

    func changes(cursor: UInt64) async throws -> SyncPage {
        await gate.pull()
        return try await base.changes(cursor: cursor)
    }

    func config(etag: String?) async throws -> (config: InboxConfig, etag: String)? {
        try await base.config(etag: etag)
    }

    func submit(_ pending: PendingSubmission) async throws -> SubmissionReceipt {
        try await base.submit(pending)
    }
}

@Test func permissionDecisionWaitsForAnInFlightSync() async throws {
    let request = try permissionRequest()
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let gate = PullGate()
    let server = ReplayTransport(snapshot([request]), drops: 0)
    let engine = try SyncEngine(account: account, transport: GatedTransport(base: server,
                                                                            gate: gate))
    try await engine.synchronize()
    await gate.arm()
    let polling = Task { try await engine.synchronize() }
    await gate.waitForPull()
    let deciding = Task {
        try await InboxActionController(engine: engine).confirmPermission(for: request,
                                                                          approveOnce: true)
    }
    try await Task.sleep(for: .milliseconds(100))
    await gate.open()
    try await polling.value
    try await deciding.value
    let state = try await engine.current().0.requests[request.identity.requestId]?.revision.state
    #expect(state == .answered)
}
