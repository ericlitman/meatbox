import Foundation
@testable import MeatboxCore
import Testing

@MainActor
private extension ControllerHarness {
    func push(_ event: NotificationEvent) async -> Bool {
        guard controller.accepts(event), await refresh(for: event) else { return false }
        return await controller.foregroundPush(event, title: "Atelier",
                                               body: "What would you change?")
    }

    func waitForRefreshes(
        _ count: Int, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        try await waitUntil("\(count) refreshes, saw \(center.refreshCalls)",
                            sourceLocation: sourceLocation) { center.refreshCalls >= count }
    }

    func checkPulls(_ count: Int) async {
        #expect(await server.snapshots == 1)
        #expect(await server.changes == count)
    }
}

@MainActor
struct NotificationTapSyncTests {
    @Test(arguments: [false, true])
    func cachedTapDoesNotWaitForChanges(restored: Bool) async throws {
        for state in [RequestState.open, .answered] {
            let request = try mixedRequests()[1].updating(state)
            let harness = try ControllerHarness([request])
            try await harness.store.refresh()
            let store: InboxStore
            let controller: NotificationController
            if restored {
                let account = harness.store.engine.drafts.account
                store = try InboxStore(engine: SyncEngine(
                    account: account,
                    transport: harness.server
                ))
                try await store.reload()
                #expect(store.freshness == .stale)
                controller = try NotificationController(
                    transport: harness.server, center: harness.center, deviceId: DeviceId("test"),
                    platform: .macos, environment: .sandbox, foreground: { true },
                    preferences: harness.defaults, store: store
                )
            } else {
                store = harness.store
                controller = harness.controller
            }
            let event = NotificationEvent(request: request, eventSeq: 1)
            let expected: NotificationRoute = state == .open
                ? .review(event.requestId, revision: event.revision)
                : .receipt(event.requestId, revision: event.revision, state: state)
            await harness.server.holdNextChanges()
            await controller.tapped(event)
            #expect(controller.consumeRoute() == expected)
            try await harness.server.waitForChangeCall(2)
            #expect(store.refreshing)
            await harness.server.release()
            try await waitUntil("the refresh to finish") { !store.refreshing }
            #expect(store.freshness == .live)
            #expect(controller.route == nil)
            await harness.checkPulls(2)
        }
    }

    @Test func coldLaunchTapAndRegistrationShareOnlyTheBootstrapPull() async throws {
        let harness = try ControllerHarness()
        let event = NotificationEvent(request: harness.request, eventSeq: 1)
        await harness.register()
        await harness.controller.visitInbox()
        #expect(await harness.server.tokens == ["01"])
        #expect(await harness.server.snapshots == 0)
        #expect(await harness.server.changes == 0)
        await harness.controller.tapped(event)
        #expect(harness.controller.route == .review(event.requestId, revision: event.revision))
        #expect(harness.center.refreshCalls == 1)
        await harness.checkPulls(1)
    }

    @Test(arguments: [false, true])
    func coldTapUsesOneIdleOrCoveringPull(join: Bool) async throws {
        let harness = try ControllerHarness()
        try await harness.store.refresh()
        let event = NotificationEvent(request: harness.request, eventSeq: 2)
        await harness.server.publish(harness.request, seq: 2)
        if join {
            await harness.server.holdNextChanges()
            let active = Task { try await harness.store.refresh() }
            try await harness.server.waitForChangeCall(2)
            let tap = Task { await harness.controller.tapped(event) }
            try await harness.waitForRefreshes(1)
            #expect(harness.controller.route == nil)
            await harness.server.release()
            try await active.value
            await tap.value
        } else {
            await harness.controller.tapped(event)
        }
        #expect(harness.controller.route == .review(event.requestId, revision: event.revision))
        await harness.checkPulls(2)
    }

    @Test func tapAndForegroundPushShareCatchUpAfterPrepublicationPage() async throws {
        let harness = try ControllerHarness()
        let second = try altered(harness.request, field: "identity", key: "requestId",
                                 value: .string("second"))
        await harness.register()
        try await harness.store.refresh()
        await harness.server.holdNextChanges()
        let active = Task { try await harness.store.refresh() }
        try await harness.server.waitForChangeCall(2)
        await harness.server.publish(second, seq: 2)
        await harness.server.publish(harness.request, seq: 3)
        let event = NotificationEvent(request: second, eventSeq: 2)
        let pushEvent = NotificationEvent(request: harness.request, eventSeq: 3)
        let tap = Task { await harness.controller.tapped(event) }
        let push = Task { await harness.push(pushEvent) }
        try await harness.waitForRefreshes(2)
        #expect(harness.controller.route == nil)
        #expect(harness.center.alerts.isEmpty)
        await harness.server.release()
        try await active.value
        await tap.value
        #expect(await push.value)
        #expect(harness.controller.route == .review(event.requestId, revision: event.revision))
        #expect(harness.store.cache.cursor == 3)
        await harness.checkPulls(3)
    }

    @Test(arguments: [false, true])
    func joinedVersionLagGetsOnlyOneCatchUp(publish: Bool) async throws {
        let base = try mixedRequests()[1]
        let revision = try altered(base, field: "revision", key: "revision",
                                   value: .number(Decimal(base.revision.revision + 1)))
        let later = try base.updating(.open, updatedAt: Timestamp("2099-01-01T00:00:00Z"))
        for request in [revision, later] {
            let harness = try ControllerHarness()
            try await harness.store.refresh()
            await harness.server.holdNextChanges()
            let active = Task { try await harness.store.refresh() }
            try await harness.server.waitForChangeCall(2)
            if publish {
                await harness.server.publish(request, seq: 2)
            }
            let event = NotificationEvent(request: request, eventSeq: 1)
            let tap = Task { await harness.controller.tapped(event) }
            try await harness.waitForRefreshes(1)
            await harness.server.release()
            try await active.value
            await tap.value
            let expected: NotificationRoute = publish
                ? .review(event.requestId, revision: event.revision) : .unavailable(.refreshFailed)
            #expect(harness.controller.route == expected)
            await harness.checkPulls(3)
        }
    }

    @Test func failedPullDoesNotClaimRemovalOrPresentAnAlert() async throws {
        let harness = try ControllerHarness()
        await harness.register()
        try await harness.store.refresh()
        await harness.server.failChanges(true)
        let event = NotificationEvent(request: harness.request, eventSeq: 2)
        await harness.controller.tapped(event)
        #expect(harness.controller.route == .unavailable(.refreshFailed))
        await harness.checkPulls(2)
        #expect(await !harness.push(event))
        #expect(harness.center.alerts.isEmpty)
        await harness.checkPulls(3)
    }

    @Test(arguments: [false, true])
    func replacingControllerDuringRefreshDropsTapAndPush(sameAccount: Bool) async throws {
        let harness = try ControllerHarness()
        await harness.register()
        await harness.server.holdNextChanges()
        let event = NotificationEvent(request: harness.request, eventSeq: 1)
        let tap = Task { await harness.controller.tapped(event) }
        try await harness.server.waitForChangeCall(1)
        let push = Task { await harness.push(event) }
        try await harness.waitForRefreshes(2)
        harness.controller.deactivate()
        let account = try sameAccount ? event.accountId : AccountId("other")
        let next = try NotificationController(
            transport: PushFixture(snapshot([]), account: account), center: harness.center,
            deviceId: DeviceId("test"), platform: .ios, environment: .sandbox,
            foreground: { true }, preferences: harness.defaults
        )
        await harness.server.release()
        await tap.value
        #expect(await !push.value)
        #expect(next.route == nil)
        #expect(harness.controller.route == nil)
        #expect(harness.center.alerts.isEmpty)
        await harness.checkPulls(1)
    }

    @Test func slowTapCannotOverwriteNewerRoute() async throws {
        let harness = try ControllerHarness()
        try await harness.store.refresh()
        let other = try altered(harness.request, field: "identity", key: "requestId",
                                value: .string("other"))
        await harness.server.publish(other, seq: 2)
        await harness.server.holdNextChanges()
        let slow = Task {
            await harness.controller.tapped(NotificationEvent(request: other, eventSeq: 2))
        }
        try await harness.server.waitForChangeCall(2)
        let event = NotificationEvent(request: harness.request, eventSeq: 1)
        await harness.controller.tapped(event)
        let route = NotificationRoute.review(event.requestId, revision: event.revision)
        #expect(harness.controller.route == route)
        try await harness.waitForRefreshes(2)
        await harness.server.release()
        await slow.value
        #expect(harness.controller.route == route)
        try await harness.server.waitForChangeCall(3)
        try await waitUntil("the refresh to finish") { !harness.store.refreshing }
        await harness.checkPulls(3)
    }

    @Test func deadlinePassingDuringRefreshExpiresTheRoute() async throws {
        let request = try altered(mixedRequests()[1], field: "revision", key: "expiresAt",
                                  value: .string("2099-01-01T00:00:00Z"))
        let deadline = try #require(request.revision.expiresAt?.date)
        var now = deadline.addingTimeInterval(-1)
        let harness = try ControllerHarness([request], now: { now })
        let event = NotificationEvent(request: request, eventSeq: 1)
        await harness.server.holdNextChanges()
        let tap = Task { await harness.controller.tapped(event) }
        try await harness.server.waitForChangeCall(1)
        now = deadline.addingTimeInterval(1)
        await harness.server.release()
        await tap.value
        #expect(harness.controller.route == .receipt(event.requestId, revision: event.revision,
                                                     state: .open))
        await harness.checkPulls(1)
    }
}

extension NotificationTapSyncTests {
    @Test func foregroundSuppressionReadsTheLiveInbox() async throws {
        for state in [RequestState.answered, .cancelled, .open] {
            let request = try mixedRequests()[1].updating(state)
            let harness = try ControllerHarness([request])
            await harness.register()
            try await harness.store.refresh()
            let event = NotificationEvent(request: request, eventSeq: 1)
            func suppressed() async -> Bool {
                await !harness.controller.foregroundPush(event, title: "Atelier",
                                                         body: "What would you change?")
            }
            if state == .open {
                let engine = harness.store.engine
                try await engine.mute(request.identity.projectId, muted: true)
                try await harness.store.reload()
                #expect(await suppressed())
                try await engine.mute(request.identity.projectId, muted: false)
                try await engine.snooze(event.requestId, until: .distantFuture)
                try await harness.store.reload()
                #expect(await suppressed())
                try await engine.snooze(event.requestId, until: nil)
                try await harness.store.reload()
                let surface = UUID()
                await harness.controller.setActiveReview(event.requestId, surface: surface)
                #expect(await suppressed())
                await harness.controller.readerDismissed(surface: surface)
                try await InboxActionController(engine: engine).answer(
                    .respond("Done"),
                    for: request
                )
                try await harness.store.reload()
            }
            #expect(await suppressed())
            #expect(harness.center.alerts.isEmpty)
            await harness.checkPulls(1)
        }
    }

    @Test func failedJoinedPullAllowsOneFreshPass() async throws {
        let harness = try ControllerHarness()
        try await harness.store.refresh()
        await harness.server.failChanges(true)
        await harness.server.holdNextChanges()
        let active = Task { try await harness.store.refresh() }
        try await harness.server.waitForChangeCall(2)
        await harness.server.failChanges(false)
        await harness.server.publish(harness.request, seq: 2)
        let event = NotificationEvent(request: harness.request, eventSeq: 2)
        let tap = Task { await harness.controller.tapped(event) }
        try await harness.waitForRefreshes(1)
        await harness.server.release()
        await #expect(throws: URLError.self) { try await active.value }
        await tap.value
        #expect(harness.controller.route == .review(event.requestId, revision: event.revision))
        await harness.checkPulls(3)
    }

    @Test func wrongAccountTapDoesNotPull() async throws {
        let harness = try ControllerHarness()
        let other = try altered(harness.request, field: "authority", key: "recipientId",
                                value: .string("other"))
        await harness.controller.tapped(NotificationEvent(request: other, eventSeq: 1))
        #expect(harness.controller.route == .unavailable(.wrongAccount))
        #expect(await harness.server.snapshots == 0)
        #expect(await harness.server.changes == 0)
    }

    @Test func answerQueuedDuringPullIsNotStranded() async throws {
        let request = try mixedRequests()[1]
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
        let server = ReplayTransport(snapshot([request]), drops: 0)
        let store = try InboxStore(engine: SyncEngine(account: account, transport: server))
        try await store.refresh()
        let (started, entering) = AsyncStream<Void>.makeStream()
        let (release, leaving) = AsyncStream<Void>.makeStream()
        await server.onNextChanges {
            entering.finish()
            for await _ in release {}
        }
        let active = Task { try await store.refresh() }
        for await _ in started {}
        try await store.perform { actions in
            try await actions.answer(.respond("Done"), for: request)
        } committed: {
            #expect(store.refreshing)
            #expect(store.cache.journal.count == 1)
            leaving.finish()
        }
        try await active.value
        #expect(store.cache.journal.isEmpty)
        #expect(store.cache.requests[request.identity.requestId]?.revision.state == .answered)
        #expect(await server.sends.count == 1)
        #expect(await server.snapshots == 1)
        #expect(await server.cursors == [1, 1, 1, 1])
    }

    @Test func answerQueuedDuringFailingPullIsSent() async throws {
        let request = try mixedRequests()[1]
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
        let server = ReplayTransport(snapshot([request]), drops: 0)
        let store = try InboxStore(engine: SyncEngine(account: account, transport: server))
        try await store.refresh()
        let (started, entering) = AsyncStream<Void>.makeStream()
        let (release, leaving) = AsyncStream<Void>.makeStream()
        await server.onNextChanges {
            entering.finish()
            for await _ in release {}
            throw URLError(.timedOut)
        }
        let active = Task { try await store.refresh() }
        for await _ in started {}
        try? await store.perform { actions in
            try await actions.answer(.respond("Done"), for: request)
        } committed: {
            leaving.finish()
        }
        _ = await active.result
        #expect(await server.sends.count == 1)
        #expect(store.cache.journal.isEmpty)
    }

    @Test func refreshAfterPublicationSeesTheCard() async throws {
        let harness = try ControllerHarness()
        try await harness.store.refresh()
        let late = try mixedRequests()[0]
        await harness.server.holdNextChanges()
        let poll = Task { try await harness.store.refresh() }
        try await harness.server.waitForChangeCall(2)
        await harness.server.publish(late, seq: 2)
        let link = Task { try await harness.store.refresh() }
        await Task.yield()
        await harness.server.release()
        try await poll.value
        try await link.value
        #expect(harness.store.cache.requests[late.identity.requestId] != nil)
    }

    @Test(arguments: [false, true], [RequestState.open, .answered])
    func extensionCommitBeforeNetwork(cold: Bool, state: RequestState) async throws {
        try await checkExtensionCommit(cold: cold, state: state)
    }
}
