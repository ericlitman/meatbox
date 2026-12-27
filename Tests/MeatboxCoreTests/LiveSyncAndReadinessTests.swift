import Foundation
@testable import MeatboxCore
import Testing

@MainActor
private final class Probe {
    var continuation: CheckedContinuation<Void, Never>?
    var finished = false

    func hold() async {
        guard !finished else { return }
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
        LiveSyncSession(store: store, transport: transport, notifications: client,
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
        try await transport.waitForPoll(1)
        #expect(harness.store.cache.cursor == 1)
        #expect(harness.center.alerts.isEmpty)
        let event = NotificationEvent(request: harness.request, eventSeq: 2)
        await harness.server.publish(harness.request, seq: 2)
        transport.onHandled = { #expect(harness.center.alerts.map(\.event) == [event]) }
        try transport.publications.continuation.yield([publication(event, remaining: 20000)])
        try await waitUntil("both probes to start") {
            summary.continuation != nil && thumbnail.continuation != nil
        }
        #expect(harness.store.cache.cursor == 2)
        let first = summaryFirst ? summary : thumbnail
        first.release()
        try await waitUntil("the first probe to finish") { first.finished }
        #expect(transport.acknowledgements.isEmpty)
        #expect(harness.center.alerts.isEmpty)
        (summaryFirst ? thumbnail : summary).release()
        try await transport.waitForHandled(1)
        #expect(transport.acknowledgements == [2])
        #expect(harness.center.alerts.map(\.event) == [event])
        #expect(await !client.receiveForegroundPush(event, title: "Atelier", body: "new"))
        #expect(harness.center.alerts.count == 1)
        await session.stop().value
        try await waitUntil("the poll to be cancelled") { transport.cancelled }
        #expect(transport.released == [transport.connections[0]])
    }

    @Test(arguments: ["app", "apns"])
    func pastDeadlineOrAlreadyPushed(owner: String) async throws {
        let harness = try ControllerHarness()
        let transport = LiveTransport()
        let session = harness.session(transport, client: harness.controller)
        session.start()
        try await transport.waitForPoll(1)
        let event = NotificationEvent(request: harness.request, eventSeq: 2)
        await harness.server.publish(harness.request, seq: 2)
        try transport.publications.continuation.yield([
            publication(event, owner: owner, remaining: owner == "app" ? 2000 : nil),
        ])
        try await transport.waitForPoll(2)
        try await waitUntil("pending alerts to clear") { harness.controller.pendingAlerts.isEmpty }
        #expect(transport.seen == [1, 2])
        #expect(harness.center.alerts.isEmpty)
        #expect(transport.acknowledgements.isEmpty)
        session.stop()
    }

    @Test(arguments: [true, false])
    func secondCardDoesNotWaitForFirst(alreadyAnswered: Bool) async throws {
        let harness = try ControllerHarness()
        let transport = LiveTransport()
        let probe = Probe()
        let first = harness.request
        let second = try altered(first, field: "identity", key: "requestId", value: .string("new"))
        let client = try harness.observing(CardReadinessCoordinator(probes: .init(
            prepareSummary: { id, _ in
                if id == first.identity.requestId {
                    await probe.hold()
                }
            }, prepareThumbnail: { _, _ in }
        )))
        let session = harness.session(transport, client: client)
        session.start()
        try await transport.waitForPoll(1)
        await harness.server.publish(first, seq: 2)
        await harness.server.publish(second, seq: 3)
        if alreadyAnswered {
            await harness.server.publish(first.updating(.answered), seq: 4)
        }
        let next = NotificationEvent(request: second, eventSeq: 3)
        try transport.publications.continuation.yield([
            publication(NotificationEvent(request: first, eventSeq: 2)), publication(next),
        ])
        try await transport.waitForPoll(2)
        if !alreadyAnswered {
            try await transport.waitForHandled(1)
            #expect(transport.acknowledgements == [3])
            try await waitUntil("the probe to start") { probe.continuation != nil }
            await harness.server.publish(first.updating(.answered), seq: 4)
            transport.publications.continuation.yield([])
            try await transport.waitForPoll(3)
            #expect(transport.seen == [1, 3, 3])
            probe.release()
        }
        try await transport.waitForHandled(2)
        #expect(transport.acknowledgements.sorted() == [2, 3])
        #expect(harness.center.alerts.map(\.event) == [next])
        session.stop()
    }

    @Test func failedLiveRefreshPreservesThePublication() async throws {
        let harness = try ControllerHarness()
        let transport = LiveTransport()
        let session = harness.session(transport, client: harness.controller)
        session.start()
        try await transport.waitForPoll(1)
        #expect(harness.center.permissionChecks == 1)
        await harness.server.failChanges(true)
        let event = NotificationEvent(request: harness.request, eventSeq: 2)
        await harness.server.publish(harness.request, seq: 2)
        try transport.publications.continuation.yield([publication(event)])
        try await harness.server.waitForChangeCall(2)
        try await waitUntil("a pending alert after the refresh") {
            harness.controller.pendingAlerts[event.requestId] != nil && !harness.store.refreshing
        }
        #expect(harness.center.alerts.isEmpty)
        #expect(transport.acknowledgements.isEmpty)
        await harness.server.failChanges(false)
        try await transport.waitForPoll(2)
        try await transport.waitForHandled(1)
        #expect(transport.seen == [1, 2])
        #expect(harness.center.alerts.map(\.event) == [event])
        session.stop()
    }

    @Test func idleWaitReplaysQueuedAnswerAfterCursorReset() async throws {
        let request = try mixedRequests()[1]
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
        let server = ReplayTransport(snapshot([request]))
        let engine = try SyncEngine(account: account, transport: server)
        let store = InboxStore(engine: engine)
        let transport = LiveTransport()
        let session = LiveSyncSession(
            store: store, transport: transport, notifications: nil,
            refresh: { await (try? store.refresh()) != nil }
        )
        session.start()
        try await transport.waitForPoll(1)
        try await InboxActionController(engine: engine).answer(.respond("queued"), for: request)
        await #expect(throws: URLError.self) { try await store.refresh() }
        await server.compact(snapshot([request.updating(.answered)], cursor: 5), pages: [])
        transport.publications.continuation.yield([])
        try await transport.waitForPoll(2)
        #expect(await server.sends.count == 2)
        #expect(store.cache.journal.isEmpty)
        #expect(store.cache.cursor == 5)
        #expect(transport.seen == [1, 1])
        session.stop()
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
        try await transport.waitForPoll(3)
        #expect(transport.polls[0].duration(to: transport.polls[1]) >= .seconds(1))
        #expect(transport.polls[1].duration(to: transport.polls[2]) >= .seconds(2))
        #expect(harness.store.cache.cursor == 2)
        #expect(harness.center.alerts.isEmpty)
        #expect(harness.center.refreshCalls == 3)
        transport.publications.continuation.yield([])
        try await transport.waitForPoll(4)
        #expect(transport.seen == [2, 2, 2, 2])
        #expect(Set(transport.connections).count == 1)
        #expect(harness.center.refreshCalls == 4)
        await session.stop().value
    }
}

extension LiveSyncAndReadinessTests {
    @Test func deniedPermissionForgetsTheAlert() async throws {
        let harness = try ControllerHarness()
        try await harness.store.refresh()
        harness.controller.state.permission = .denied
        let event = NotificationEvent(request: harness.request, eventSeq: 1)
        #expect(await !harness.controller.receiveForegroundPush(event, title: "", body: ""))
        #expect(harness.controller.pendingAlerts.isEmpty)
    }

    @Test func failedPresentationDoesNotCancelThePush() async throws {
        let harness = try ControllerHarness()
        let client = harness.controller
        let transport = LiveTransport()
        let event = NotificationEvent(request: harness.request, eventSeq: 1)
        await client.loadPermission()
        harness.center.canPresent = false
        try client.receiveLive(publication(event, remaining: 20000), at: .now, transport: transport)
        let pending = try #require(client.pendingAlerts[event.requestId])
        _ = await pending.task?.value
        #expect(harness.center.alerts.isEmpty)
        #expect(transport.acknowledgements.isEmpty)
        harness.center.canPresent = true
        #expect(await harness.refresh())
        _ = await pending.task?.value
        #expect(harness.center.alerts.map(\.event) == [event])
        #expect(transport.acknowledgements == [1])
    }

    @Test func failedThumbnailIsRetriedBeforeReadiness() async throws {
        let harness = try ControllerHarness()
        try await harness.store.refresh()
        var attempts = 0
        let readiness = CardReadinessCoordinator(probes: .init(
            prepareSummary: { _, _ in },
            prepareThumbnail: { _, _ in
                attempts += 1
                if attempts == 1 {
                    throw URLError(.networkConnectionLost)
                }
            }
        ))
        let event = NotificationEvent(request: harness.request, eventSeq: 1)
        #expect(await readiness.waitUntilReady(for: event, in: harness.store,
                                               activeAccountId: event.accountId) == .ready)
        #expect(attempts == 2)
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
            store: store, transport: transport, notifications: nil,
            refresh: { await (try? store.refresh()) != nil }
        )
        session.start()
        try await transport.waitForPoll(1)
        try await InboxActionController(engine: engine)
            .confirmPermission(for: request, approveOnce: true)
        #expect(try await engine.current().0.requests[request.identity.requestId]?
            .revision.state == .answered)
        await session.stop().value
    }

    @Test func fallbackRequiresVerifiedIdentityAndMissingAccountHeader() async throws {
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let wrong = try RoutingServer { _ in
            "HTTP/1.1 404 Not Found\r\nX-Meatbox-Account-Id: other\r\nContent-Length: 0\r\n\r\n"
        }
        let rejected = try await wrong.transport(root: root)
        await #expect(throws: InboxError.wrongAccount) {
            try await rejected.waitForPublications(connectionId: "mac", cursor: 0, seenSeq: 0,
                                                   configVersion: nil, waitSeconds: 25)
        }
        let old = try RoutingServer { _ in
            "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n"
        }
        let transport = try await old.transport(root: root)
        let harness = try ControllerHarness()
        harness.controller.state.permission = .authorized
        let start = ContinuousClock.now
        let session = LiveSyncSession(
            store: harness.store, transport: transport, notifications: harness.controller,
            refresh: { await harness.refresh() }
        )
        session.start()
        try await harness.server.waitForChangeCall(2, timeout: .seconds(45))
        #expect(start.duration(to: .now) >= .seconds(15))
        #expect(harness.center.alerts.isEmpty)
        await session.stop().value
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
        try await waitUntil("the probe to finish") { probe.finished }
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
        try await waitUntil("the probe to start") { probe.continuation != nil }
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
        try await waitUntil("the retried alert") { !harness.center.alerts.isEmpty }
        #expect(await harness.refresh())
        #expect(harness.center.alerts.map(\.event) == [event])
    }
}
