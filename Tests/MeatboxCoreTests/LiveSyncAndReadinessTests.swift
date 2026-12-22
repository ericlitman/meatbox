import Foundation
@testable import MeatboxCore
import Testing

@MainActor
private final class LiveTransport: LiveSyncTransport {
    var push = false
    var expires = false
    var committed = true
    var lostResponse = false
    var drops = 0
    var opens = 0
    var renewals = 0
    var polls: [ContinuousClock.Instant] = []
    var acknowledgements: [UInt64] = []
    var released: [String] = []
    var cancelled = false
    let publications = AsyncStream.makeStream(of: [NotificationEvent].self)

    func state(through seq: UInt64) -> LiveSyncSessionState {
        LiveSyncSessionState(sessionId: "session-\(opens)", startSeq: 1, ackedSeq: seq,
                             leaseExpiresAtMs: 0, leaseActive: !expires || opens > 1,
                             pushActive: push, grantedThroughSeq: seq)
    }

    func openLiveSync(leaseSeconds: Int) -> LiveSyncOutcome<LiveSyncSessionState> {
        #expect(leaseSeconds == 40)
        opens += 1
        return .value(state(through: 1))
    }

    func updateLiveSync(
        sessionId: String, ackSeq: UInt64?, leaseSeconds: Int
    ) throws -> LiveSyncOutcome<LiveSyncSessionState> {
        #expect(leaseSeconds == 40)
        #expect(sessionId == "session-1")
        guard let seq = ackSeq else {
            renewals += 1
            return .value(state(through: 1))
        }
        acknowledgements.append(seq)
        if lostResponse, acknowledgements.count == 1 {
            throw URLError(.networkConnectionLost)
        }
        return .value(state(through: committed ? seq : 1))
    }

    func pollLiveSync(
        sessionId _: String, cursor _: UInt64, afterSeq _: UInt64, configVersion _: UInt64?,
        waitSeconds: Int
    ) async throws -> LiveSyncOutcome<LiveSyncPollResult> {
        #expect(waitSeconds == 25)
        polls.append(.now)
        if polls.count <= drops {
            throw URLError(.networkConnectionLost)
        }
        for await events in publications.stream {
            return .value(LiveSyncPollResult(leaseActive: true, pushActive: push,
                                             changed: !events.isEmpty, publications: events))
        }
        cancelled = Task.isCancelled
        throw CancellationError()
    }

    func releaseLiveSync(sessionId: String) {
        released.append(sessionId)
    }

    func waitForPoll(_ number: Int) async {
        while polls.count < number {
            await Task.yield()
        }
    }
}

@MainActor
private final class Probe {
    var continuation: CheckedContinuation<Void, Never>?
    var finished = false

    func hold() async {
        await withCheckedContinuation { continuation = $0 }
        finished = true
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
private extension ControllerHarness {
    func observing(_ readiness: CardReadinessCoordinator) throws -> NotificationController {
        let client = try NotificationController(
            transport: server, center: center, deviceId: DeviceId("live"),
            platform: .macos, environment: .sandbox, foreground: { false },
            preferences: defaults, store: store, readiness: readiness
        )
        client.state.permission = .authorized
        return client
    }

    func session(
        _ transport: LiveTransport, client: NotificationController
    ) -> LiveSyncSession {
        LiveSyncSession(store: store, transport: transport, notifications: { client },
                        refresh: { await self.refresh() })
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor
struct LiveSyncAndReadinessTests {
    @Test(arguments: [true, false])
    func publicationWaitsForBothProbes(summaryFirst: Bool) async throws {
        let harness = try ControllerHarness()
        let transport = LiveTransport()
        let summary = Probe()
        let thumbnail = Probe()
        let readiness = CardReadinessCoordinator(probes: .init(
            prepareSummary: { _, _ in await summary.hold() },
            prepareThumbnail: { _, _ in await thumbnail.hold() }
        ))
        let client = try harness.observing(readiness)
        let session = harness.session(transport, client: client)
        session.start()
        await transport.waitForPoll(1)
        #expect(harness.store.cache.cursor == 1)
        #expect(harness.center.alerts.isEmpty)
        let event = NotificationEvent(request: harness.request, eventSeq: 2)
        await harness.server.publish(harness.request, seq: 2)
        transport.publications.continuation.yield([event])
        while summary.continuation == nil || thumbnail.continuation == nil {
            await Task.yield()
        }
        #expect(harness.store.cache.cursor == 2)
        let first = summaryFirst ? summary : thumbnail
        first.release()
        while !first.finished {
            await Task.yield()
        }
        #expect(transport.acknowledgements.isEmpty)
        #expect(harness.center.alerts.isEmpty)
        (summaryFirst ? thumbnail : summary).release()
        await transport.waitForPoll(2)
        #expect(transport.acknowledgements == [2])
        #expect(harness.center.alerts.map(\.event) == [event])
        await client.presentLiveEvents([event], in: harness.store)
        #expect(harness.center.alerts.count == 1)
        await session.stop(releaseLease: true)
        while !transport.cancelled {
            await Task.yield()
        }
        #expect(transport.released == ["session-1"])
    }

    struct Acknowledgement: Sendable {
        let push: Bool
        let expired: Bool
        let lost: Bool
        let committed: Bool
        let alerts: Int
    }

    @Test(arguments: [
        Acknowledgement(push: false, expired: true, lost: false, committed: false, alerts: 1),
        Acknowledgement(push: false, expired: false, lost: true, committed: false, alerts: 1),
        Acknowledgement(push: true, expired: true, lost: false, committed: false, alerts: 0),
        Acknowledgement(push: true, expired: true, lost: true, committed: false, alerts: 0),
        Acknowledgement(push: true, expired: true, lost: true, committed: true, alerts: 1),
        Acknowledgement(push: true, expired: false, lost: true, committed: true, alerts: 1),
    ])
    func expiryAndLostResponses(row: Acknowledgement) async throws {
        let harness = try ControllerHarness()
        let transport = LiveTransport()
        transport.push = row.push
        transport.committed = row.committed
        transport.lostResponse = row.lost
        harness.controller.state.permission = .provisional
        let session = harness.session(transport, client: harness.controller)
        session.start()
        await transport.waitForPoll(1)
        transport.expires = row.expired
        await harness.server.publish(harness.request, seq: 2)
        let event = NotificationEvent(request: harness.request, eventSeq: 2)
        transport.publications.continuation.yield([event])
        await transport.waitForPoll(2)
        #expect(transport.acknowledgements == (row.push && row.lost ? [2, 2] : [2]))
        #expect(harness.center.alerts.count == row.alerts)
        await session.stop(releaseLease: true)
    }

    @Test func reconnectSpacesRetriesAndDoesNotAnnounceCatchUp() async throws {
        let harness = try ControllerHarness()
        let transport = LiveTransport()
        harness.controller.state.permission = .authorized
        try await harness.store.refresh()
        await harness.server.publish(harness.request, seq: 2)
        transport.drops = 2
        let session = harness.session(transport, client: harness.controller)
        session.start()
        await transport.waitForPoll(3)
        #expect(transport.polls[0].duration(to: transport.polls[1]) >= .seconds(1))
        #expect(transport.polls[1].duration(to: transport.polls[2]) >= .seconds(2))
        #expect(harness.store.cache.cursor == 2)
        #expect(harness.center.alerts.isEmpty)
        #expect(harness.center.refreshCalls == 3)
        transport.publications.continuation.yield([])
        await transport.waitForPoll(4)
        #expect(transport.renewals == 1)
        #expect(harness.center.refreshCalls == 3)
        await session.stop(releaseLease: true)
    }

    @Test func parkedPollDoesNotBlockConfirmation() async throws {
        let request = try permissionRequest()
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
        let server = ReplayTransport(snapshot([request]), drops: 0)
        let engine = try SyncEngine(account: account, transport: server)
        let store = InboxStore(engine: engine)
        let transport = LiveTransport()
        let session = LiveSyncSession(
            store: store, transport: transport, notifications: { nil },
            refresh: { await (try? store.refresh()) != nil }
        )
        session.start()
        await transport.waitForPoll(1)
        try await InboxActionController(engine: engine)
            .confirmPermission(for: request, approveOnce: true)
        #expect(try await engine.current().0.requests[request.identity.requestId]?
            .revision.state == .answered)
        await session.stop(releaseLease: true)
    }

    @Test func fallbackRequiresVerifiedIdentityAndMissingAccountHeader() async throws {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let wrong = try RoutingServer { _ in
            "HTTP/1.1 404 Not Found\r\nX-Meatbox-Account-Id: other\r\nContent-Length: 0\r\n\r\n"
        }
        let rejected = try await wrong.transport(root: root)
        await #expect(throws: InboxError.wrongAccount) {
            try await rejected.openLiveSync(leaseSeconds: 40)
        }
        let old = try RoutingServer { _ in
            "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n"
        }
        let transport = try await old.transport(root: root)
        let harness = try ControllerHarness()
        harness.controller.state.permission = .authorized
        let start = ContinuousClock.now
        let session = LiveSyncSession(
            store: harness.store, transport: transport, notifications: { harness.controller },
            refresh: { await harness.refresh() }
        )
        session.start()
        await harness.server.waitForChangeCall(2)
        #expect(start.duration(to: .now) >= .seconds(15))
        #expect(harness.center.alerts.isEmpty)
        await session.stop(releaseLease: true)
        await transport.stop()
        await rejected.stop()
    }

    @Test func deadlineCannotBypassCommittedCoverage() async throws {
        let harness = try ControllerHarness()
        let probe = Probe()
        let readiness = CardReadinessCoordinator(probes: .init(
            prepareSummary: { _, _ in await probe.hold() }, prepareThumbnail: { _, _ in }
        ), deadline: .milliseconds(10))
        let event = NotificationEvent(request: harness.request, eventSeq: 1)
        let account = event.accountId
        #expect(await readiness.waitUntilReady(for: event, in: harness.store,
                                               activeAccountId: account) == .notEligible)
        #expect(probe.continuation == nil)
        try await harness.store.refresh()
        #expect(await readiness.waitUntilReady(for: event, in: harness.store,
                                               activeAccountId: account) == .timedOut)
        #expect(!probe.finished)
        probe.release()
        while !probe.finished {
            await Task.yield()
        }
    }

    @Test(arguments: [true, false])
    func obsoleteDuringPreparation(accountChanged: Bool) async throws {
        let harness = try ControllerHarness()
        let probe = Probe()
        let client = try harness.observing(CardReadinessCoordinator(probes: .init(
            prepareSummary: { _, _ in await probe.hold() }, prepareThumbnail: { _, _ in }
        )))
        let event = NotificationEvent(request: harness.request, eventSeq: 1)
        let receiving = Task {
            await client.receiveForegroundPush(event, title: "Atelier", body: "old")
        }
        while probe.continuation == nil {
            await Task.yield()
        }
        if accountChanged {
            client.deactivate()
        } else {
            await harness.server.publish(harness.request.updating(.answered), seq: 2)
            try await harness.store.refresh()
        }
        probe.release()
        #expect(await !receiving.value)
        #expect(harness.center.alerts.isEmpty)
    }

    @Test func failedForegroundPushIsRetriedOnlyOnceAfterSync() async throws {
        let harness = try ControllerHarness()
        let client = harness.controller
        client.state.permission = .authorized
        try await harness.store.refresh()
        let event = NotificationEvent(request: harness.request, eventSeq: 2)
        await harness.server.failChanges(true)
        #expect(await !client.receiveForegroundPush(event, title: "Atelier", body: "new"))
        #expect(harness.center.alerts.isEmpty)
        await harness.server.failChanges(false)
        await harness.server.publish(harness.request, seq: 2)
        #expect(await harness.refresh())
        let pulls = await harness.server.changes
        await client.retryDeferredForegroundPushes()
        await client.retryDeferredForegroundPushes()
        #expect(await harness.server.changes == pulls)
        #expect(harness.center.alerts.map(\.event) == [event])
    }
}
