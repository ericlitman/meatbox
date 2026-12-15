import Foundation
@testable import MeatboxCore
import Testing

@MainActor
struct ControllerHarness {
    let request: DecisionRequest
    let server: PushFixture
    let center = NotificationFixture()
    let defaults: UserDefaults
    let removals: PushRemovalRegistry
    let controller: NotificationController

    init(_ requests: [DecisionRequest] = [], cursor: UInt64 = 1) throws {
        request = try mixedRequests()[1]
        let account = request.authority.recipientId
        server = PushFixture(snapshot(requests.isEmpty ? [request] : requests, cursor: cursor),
                             account: account)
        let name = UUID().uuidString
        defaults = try #require(UserDefaults(suiteName: name))
        removals = try PushRemovalRegistry(preferences: defaults, deviceId: DeviceId("test"))
        controller = try NotificationController(
            transport: server, center: center, deviceId: DeviceId("test"),
            platform: .ios, environment: .sandbox, preferences: defaults
        )
    }

    func enable() async {
        await controller.setEnabled(true)
        await controller.didRegister(Data([1]))
    }
}

private func liveState() -> NotificationState {
    var state = NotificationState()
    state.enabled = true
    state.permission = .authorized
    return state
}

@Test @MainActor func registrationInFlightCannotEraseOptOut() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await controller.setEnabled(true)
    await harness.server.holdRegistrations()
    await harness.server.failDeletes(true)
    let registering = Task { await controller.didRegister(Data([1])) }
    while await harness.server.tokens.isEmpty {
        await Task.yield()
    }
    let removing = Task { await controller.setEnabled(false) }
    while controller.state.registration != .removalPending {
        await Task.yield()
    }
    await harness.server.release()
    await registering.value
    await removing.value
    #expect(harness.removals.contains(harness.request.authority.recipientId))
    #expect(controller.state.registration == .removalPending)
    await harness.server.failDeletes(false)
    await controller.reconnect()
    #expect(await harness.server.deletes == 2)
    #expect(harness.removals.accounts.isEmpty)
}

@Test @MainActor func offlineDisconnectRetriesServerRemoval() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.enable()
    await harness.server.failDeletes(true)
    await controller.disconnect()
    #expect(controller.state.registration == .removalPending)
    #expect(!controller.state.enabled)
    await harness.server.failDeletes(false)
    await controller.reconnect()
    #expect(await harness.server.deletes == 2)
    #expect(controller.state.registration == .disabled)
    #expect(harness.removals.accounts.isEmpty)
}

@Test func stagedEvaluationDoesNotSuppressPublication() throws {
    let open = try mixedRequests()[1]
    let account = open.authority.recipientId
    let event = NotificationEvent(request: open, eventSeq: 2)
    var policy = NotificationPolicyEngine()
    var cache = InboxCache()
    try cache.reset(snapshot([open.updating(.staged)], cursor: 2), account: account)
    #expect(policy.alert(for: event, activeAccountId: account, cache: cache,
                         state: liveState()) == nil)
    try cache.reset(snapshot([open], cursor: 2), account: account)
    #expect(policy.alert(for: event, activeAccountId: account, cache: cache,
                         state: liveState()) != nil)
}

@Test func reopenedRequestAlertsAgain() throws {
    let open = try mixedRequests()[1]
    let account = open.authority.recipientId
    var policy = NotificationPolicyEngine()
    var cache = InboxCache()
    try cache.reset(snapshot([open], cursor: 1), account: account)
    let first = NotificationEvent(request: open, eventSeq: 1)
    #expect(policy.alert(for: first, activeAccountId: account, cache: cache,
                         state: liveState()) != nil)
    let replied = try open.updating(.open, updatedAt: Timestamp("2026-06-10T10:00:00Z"))
    try cache.reset(snapshot([replied], cursor: 3), account: account)
    let reopened = NotificationEvent(request: replied, eventSeq: 3)
    #expect(policy.alert(for: reopened, activeAccountId: account, cache: cache,
                         state: liveState()) != nil)
    #expect(policy.alert(for: reopened, activeAccountId: account, cache: cache,
                         state: liveState()) == nil)
    #expect(policy.alert(for: first, activeAccountId: account, cache: cache,
                         state: liveState()) == nil)
}

@Test @MainActor func foregroundPushReconcilesBadgeAndStaleAlerts() async throws {
    let request = try mixedRequests()[1]
    let other = try altered(request, field: "identity", key: "requestId",
                            value: .string("elsewhere"))
    let harness = try ControllerHarness([request, other.updating(.answered)], cursor: 3)
    await harness.enable()
    harness.center.events = ["stale": NotificationEvent(request: other, eventSeq: 2)]
    let event = NotificationEvent(request: request, eventSeq: 3)
    #expect(await harness.controller.foregroundPush(event, title: "Meatbox",
                                                    body: "New decision waiting"))
    #expect(harness.center.events.isEmpty)
    #expect(harness.center.badge == 1)
}

@Test @MainActor func slowTapCannotOverwriteNewerRoute() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    let event = NotificationEvent(request: harness.request, eventSeq: 1)
    await harness.server.holdNextSnapshot()
    let slow = Task { await controller.tapped(event) }
    while await harness.server.refreshes == 0 {
        await Task.yield()
    }
    await harness.server.update(snapshot([harness.request.updating(.answered)], cursor: 2))
    await controller.tapped(event)
    #expect(controller.route == .receipt(
        event.requestId,
        revision: event.revision,
        state: .answered
    ))
    await harness.server.release()
    await slow.value
    #expect(controller.route == .receipt(
        event.requestId,
        revision: event.revision,
        state: .answered
    ))
}

@Test @MainActor func hiddenPreviewReplacesGenericRemoteAlert() async throws {
    let harness = try ControllerHarness(cursor: 2)
    let controller = harness.controller
    await harness.enable()
    await controller.setPreview(.hidden)
    let hidden = NotificationEvent(request: harness.request, eventSeq: 1)
    #expect(await !controller.foregroundPush(hidden, title: "Meatbox",
                                             body: "New decision waiting"))
    #expect(harness.center.alerts.map(\.body) == [nil])
    await controller.setPreview(.generic)
    let replied = try harness.request.updating(.open, updatedAt: Timestamp("2026-06-10T10:00:00Z"))
    await harness.server.update(snapshot([replied], cursor: 2))
    let generic = NotificationEvent(request: replied, eventSeq: 2)
    #expect(await controller.foregroundPush(generic, title: "Meatbox",
                                            body: "New decision waiting"))
    #expect(harness.center.alerts.count == 1)
}

private func change(_ request: DecisionRequest, seq: UInt64) -> SyncChange {
    SyncChange(seq: seq, request: .supported(request), deliveryState: nil, draft: nil)
}

private func cache(_ requests: [DecisionRequest], cursor: UInt64) throws -> InboxCache {
    var cache = InboxCache()
    try cache.reset(snapshot(requests, cursor: cursor), account: requests[0].authority.recipientId)
    return cache
}

@Test @MainActor func foregroundSyncClearsAlertsClosedElsewhere() async throws {
    let harness = try ControllerHarness()
    await harness.enable()
    harness.center.events = ["open": NotificationEvent(request: harness.request, eventSeq: 1)]
    let answered = harness.request.updating(.answered)
    try await harness.controller.foregroundSync(change(answered, seq: 2),
                                                cache: cache([answered], cursor: 2))
    #expect(harness.center.events.isEmpty)
    #expect(harness.center.badge == 0)
}

@Test @MainActor func stagedDeltaInPageAlertsOnce() async throws {
    let harness = try ControllerHarness()
    await harness.enable()
    let open = harness.request
    let page = try cache([open], cursor: 3)
    await harness.controller.foregroundSync(change(open.updating(.staged), seq: 2), cache: page)
    await harness.controller.foregroundSync(change(open, seq: 3), cache: page)
    #expect(harness.center.alerts.count == 1)
}

@Test @MainActor func routeOnlyUpdateDoesNotAlertAgain() async throws {
    let harness = try ControllerHarness()
    await harness.enable()
    let open = harness.request
    try await harness.controller.foregroundSync(
        change(open, seq: 1),
        cache: cache([open], cursor: 1)
    )
    try await harness.controller.foregroundSync(
        change(open, seq: 2),
        cache: cache([open], cursor: 2)
    )
    #expect(harness.center.alerts.count == 1)
    let replied = try open.updating(.open, updatedAt: Timestamp("2026-06-10T10:00:00Z"))
    try await harness.controller.foregroundSync(change(replied, seq: 3),
                                                cache: cache([replied], cursor: 3))
    #expect(harness.center.alerts.count == 2)
}

@Test @MainActor func deadlinePassingDuringRefreshExpiresTheRoute() async throws {
    let base = try mixedRequests()[1]
    let formatter = ISO8601DateFormatter()
    let expiring = try altered(base, field: "revision", key: "expiresAt",
                               value: .string(formatter.string(from: Date().addingTimeInterval(2))))
    let deadline = try #require(expiring.revision.expiresAt?.date)
    let server = PushFixture(snapshot([expiring]), account: base.authority.recipientId)
    await server.holdNextSnapshot()
    let event = NotificationEvent(request: expiring, eventSeq: 1)
    let resolving = Task {
        await NotificationRouteResolver.resolve(event, transport: server,
                                                activeAccountId: { event.accountId })
    }
    while await server.refreshes == 0 {
        await Task.yield()
    }
    while Date() <= deadline {
        try await Task.sleep(for: .milliseconds(50))
    }
    await server.release()
    #expect(await resolving.value == .receipt(
        event.requestId,
        revision: event.revision,
        state: .open
    ))
}

@Test @MainActor func unmutedReferenceArtifactAlertsAndRoutes() async throws {
    let artifact = try #require(try mixedRequests().first {
        InteractionKind($0.interaction) == .artifact
    }).updating(.reference)
    let account = artifact.authority.recipientId
    let event = NotificationEvent(request: artifact, eventSeq: 1)
    let current = try cache([artifact], cursor: 1)
    var state = liveState()
    var policy = NotificationPolicyEngine()
    #expect(policy.alert(for: event, activeAccountId: account, cache: current, state: state) == nil)
    state.quietArtifactsMuted = false
    let alert = policy.alert(for: event, activeAccountId: account, cache: current, state: state)
    #expect(alert?.body == "New update ready")
    let server = PushFixture(snapshot([artifact]), account: account)
    let route = await NotificationRouteResolver.resolve(event, transport: server,
                                                        activeAccountId: { account })
    #expect(route == .receipt(event.requestId, revision: event.revision, state: .reference))
    let kept = NotificationPolicyEngine.reconciliation(
        cache: current, freshness: .live, accountId: account, delivered: ["artifact": event]
    )
    #expect(kept.remove.isEmpty)
}

@Test @MainActor func onlyAFreshTokenRefreshesTheRegistration() async throws {
    let harness = try ControllerHarness()
    await harness.enable()
    await harness.controller.setPreview(.hidden)
    await harness.controller.setQuietArtifactsMuted(false)
    let sent = await harness.server.registrations
    #expect(sent.map(\.tokenRefreshed) == [true, false, false])
    #expect(sent.map(\.quietArtifactsMuted) == [true, true, false])
}

@Test @MainActor func offlineDisconnectRetriesAfterAccountSwitch() async throws {
    let harness = try ControllerHarness()
    await harness.enable()
    await harness.server.failDeletes(true)
    await harness.controller.disconnect()
    await harness.server.failDeletes(false)
    let first = harness.request.authority.recipientId
    let firstServer = harness.server
    let second = try PushFixture(snapshot([]), account: AccountId("second"))
    let switched = try NotificationController(
        transport: second, center: harness.center, deviceId: DeviceId("test"),
        platform: .ios, environment: .sandbox, preferences: harness.defaults,
        transportFor: { $0 == first ? firstServer : nil }
    )
    await switched.reconnect()
    #expect(await firstServer.deletes == 2)
    #expect(await second.deletes == 0)
    #expect(harness.removals.accounts.isEmpty)
}

@Test @MainActor func restorationWaitsForTheFirstInboxVisit() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    harness.center.determined = false
    #expect(controller.state.enabled)
    #expect(controller.needsFirstVisit)
    await controller.reconnect()
    #expect(harness.center.prompts == 0)
    #expect(harness.center.registrations == 0)
    await controller.visitInbox()
    await controller.visitInbox()
    #expect(harness.center.prompts == 1)
    #expect(harness.center.registrations == 1)
    #expect(!controller.needsFirstVisit)
    await controller.didRegister(Data([7]))
    await controller.didRegister(Data([7]))
    #expect(await harness.server.tokens == ["07"])
    controller.deactivate()
    await controller.didRegister(Data([8]))
    controller.registrationFailed(URLError(.cancelled))
    #expect(await harness.server.tokens == ["07"])
}

@Test @MainActor func removalPreservesBothDeliberateChoices() async throws {
    for choice in [false, true] {
        let harness = try ControllerHarness()
        let controller = harness.controller
        let account = harness.request.authority.recipientId
        let device = try DeviceId("test")
        harness.center.determined = false
        await controller.paired(enabled: choice, foreground: true)
        #expect(harness.center.prompts == (choice ? 1 : 0))
        await controller.disconnect()
        let saved = NotificationController.preference(account: account, device: device,
                                                      defaults: harness.defaults)
        #expect(saved == choice)
        let restored = NotificationController(
            transport: harness.server, center: harness.center, deviceId: device,
            platform: .ios, environment: .sandbox, preferences: harness.defaults
        )
        #expect(restored.state.enabled == choice)
        await restored.visitInbox()
        #expect(harness.center.prompts == (choice ? 1 : 0))
    }
}

@Test @MainActor func deniedPairStaysEnabledAndRepairsWithoutAnotherPrompt() async throws {
    let harness = try ControllerHarness()
    harness.center.determined = false
    harness.center.allowed = false
    await harness.controller.paired(enabled: true, foreground: true)
    #expect(harness.controller.state.enabled)
    #expect(harness.controller.state.statusText == "Blocked by iOS")
    #expect(harness.center.registrations == 0)
    harness.center.allowed = true
    await harness.controller.reconnect()
    #expect(harness.center.prompts == 1)
    #expect(harness.center.registrations == 1)
}

@Test @MainActor func backgroundPairDefersPromptUntilVisit() async throws {
    let harness = try ControllerHarness()
    harness.center.determined = false
    await harness.controller.paired(enabled: true, foreground: false)
    await harness.controller.reconnect()
    #expect(harness.center.prompts == 0)
    await harness.controller.visitInbox()
    #expect(harness.center.prompts == 1)
}
