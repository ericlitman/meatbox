import Foundation
@testable import MeatboxCore
import Testing

@MainActor
final class ControllerHarness {
    let request: DecisionRequest
    let server: PushFixture
    let center = NotificationFixture()
    let defaults: UserDefaults
    let removals: PushRemovalRegistry
    let controller: NotificationController
    let store: InboxStore
    private let root = testDirectory()

    init(
        _ requests: [DecisionRequest] = [], cursor: UInt64 = 1,
        now: @escaping @MainActor () -> Date = Date.init
    ) throws {
        request = try mixedRequests()[1]
        let account = request.authority.recipientId
        server = PushFixture(snapshot(requests.isEmpty ? [request] : requests, cursor: cursor),
                             account: account)
        let directory = AccountDirectory(root: root, accountId: account)
        store = try InboxStore(engine: SyncEngine(account: directory, transport: server))
        let name = UUID().uuidString
        defaults = try #require(UserDefaults(suiteName: name))
        removals = try PushRemovalRegistry(preferences: defaults, deviceId: DeviceId("test"))
        controller = try NotificationController(
            transport: server, center: center, deviceId: DeviceId("test"),
            platform: .ios, environment: .sandbox, foreground: { [center] in center.foreground },
            preferences: defaults, store: store, refreshInbox: { [weak center, weak store] event in
                guard let center, let store else { return false }
                return await Self.refresh(store, center: center, for: event)
            }, now: now
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    private static func refresh(
        _ store: InboxStore, center: NotificationFixture, for event: NotificationEvent?
    ) async -> Bool {
        guard let controller = center.controller, controller.store === store else { return false }
        center.refreshCalls += 1
        do {
            try await store.refresh(for: event)
        } catch { return false }
        guard center.controller === controller else { return false }
        await controller.reconcile(store.cache, freshness: store.freshness)
        return center.controller === controller
    }

    @discardableResult func refresh(for event: NotificationEvent? = nil) async -> Bool {
        await Self.refresh(store, center: center, for: event)
    }

    func register() async {
        await controller.reconnect()
        await controller.didRegister(Data([1]))
    }
}

private func liveState() -> NotificationState {
    var state = NotificationState()
    state.permission = .authorized
    return state
}

@Test @MainActor func registrationInFlightCannotEraseAccountRemoval() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await controller.reconnect()
    await harness.server.holdRegistrations()
    await harness.server.failDeletes(true)
    let registering = Task { await controller.didRegister(Data([1])) }
    try await waitUntil("the token registration") { await !harness.server.tokens.isEmpty }
    let removing = Task { await controller.disconnect() }
    try await waitUntil("the pending removal") { controller.state.registration == .removalPending }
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
    await harness.register()
    await harness.server.failDeletes(true)
    await controller.disconnect()
    #expect(controller.state.registration == .removalPending)
    #expect(controller.activeAccountId == nil)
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
    await harness.register()
    harness.center.events = ["stale": NotificationEvent(request: other, eventSeq: 2)]
    let event = NotificationEvent(request: request, eventSeq: 3)
    #expect(await harness.refresh(for: event))
    #expect(await harness.controller.foregroundPush(event, title: "Atelier",
                                                    body: "What would you change?"))
    #expect(harness.center.events.isEmpty)
    #expect(harness.center.badge == 1)
}

@Test(arguments: [true, false])
@MainActor func currentDecisionReplacesGenericRemoteAlert(sounds: Bool) async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await controller.setSoundsEnabled(sounds).value
    await harness.register()
    let event = NotificationEvent(request: harness.request, eventSeq: 1)
    #expect(await harness.refresh(for: event))
    #expect(await !controller.foregroundPush(event, title: "Meatbox",
                                             body: "New decision waiting"))
    #expect(harness.center.alerts.map(\.title) == ["Atelier"])
    #expect(harness.center.alerts.map(\.body) == ["What would you change?"])
    #expect(harness.center.alerts.map(\.sound) == [sounds])
    let replied = try harness.request.updating(.open, updatedAt: Timestamp("2026-06-10T10:00:00Z"))
    await harness.server.publish(replied, seq: 2)
    let updated = NotificationEvent(request: replied, eventSeq: 2)
    #expect(await harness.refresh(for: updated))
    #expect(await controller.foregroundPush(updated, title: "Atelier",
                                            body: "What would you change?"))
    #expect(await !controller.foregroundPush(updated, title: "Atelier",
                                             body: "What would you change?"))
    #expect(harness.center.alerts.count == 1)
    #expect(await harness.server.snapshots == 1)
    #expect(await harness.server.changes == 2)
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
    await harness.register()
    harness.center.events = ["open": NotificationEvent(request: harness.request, eventSeq: 1)]
    let answered = harness.request.updating(.answered)
    try await harness.controller.foregroundSync(change(answered, seq: 2),
                                                cache: cache([answered], cursor: 2))
    #expect(harness.center.events.isEmpty)
    #expect(harness.center.badge == 0)
}

@Test(arguments: [true, false])
@MainActor func stagedDeltaInPageAlertsOnce(sounds: Bool) async throws {
    let harness = try ControllerHarness()
    await harness.controller.setSoundsEnabled(sounds).value
    await harness.register()
    let open = harness.request
    let page = try cache([open], cursor: 3)
    await harness.controller.foregroundSync(change(open.updating(.staged), seq: 2), cache: page)
    await harness.controller.foregroundSync(change(open, seq: 3), cache: page)
    #expect(harness.center.alerts.map(\.sound) == [sounds])
}

@Test @MainActor func routeOnlyUpdateDoesNotAlertAgain() async throws {
    let harness = try ControllerHarness()
    await harness.register()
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

@Test @MainActor func unmutedReferenceArtifactAlertsAndRoutes() throws {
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
    #expect(alert?.title == "Fieldwork")
    #expect(alert?.body == "What changed in the field notes?")
    let route = NotificationRouteResolver.resolve(event, in: current, activeAccountId: account)
    #expect(route == .receipt(event.requestId, revision: event.revision, state: .reference))
    let kept = NotificationPolicyEngine.reconciliation(
        cache: current, freshness: .live, accountId: account, delivered: ["artifact": event]
    )
    #expect(kept.remove.isEmpty)
}

@Test @MainActor func onlyAFreshTokenRefreshesTheRegistration() async throws {
    let harness = try ControllerHarness()
    #expect(harness.controller.state.soundsEnabled)
    await harness.register()
    await harness.controller.setQuietArtifactsMuted(false)
    let update = harness.controller.setSoundsEnabled(false)
    #expect(!harness.controller.state.soundsEnabled)
    await update.value
    let sent = await harness.server.registrations
    #expect(sent.map(\.tokenRefreshed) == [true, false, false])
    #expect(sent.map(\.quietArtifactsMuted) == [true, false, false])
    #expect(sent.map(\.soundsEnabled) == [true, true, false])
}

@Test @MainActor func offlineDisconnectRetriesAfterAccountSwitch() async throws {
    let harness = try ControllerHarness()
    await harness.register()
    await harness.server.failDeletes(true)
    await harness.controller.disconnect()
    await harness.server.failDeletes(false)
    let first = harness.request.authority.recipientId
    let firstServer = harness.server
    let second = try PushFixture(snapshot([]), account: AccountId("second"))
    let switched = try NotificationController(
        transport: second, center: harness.center, deviceId: DeviceId("test"),
        platform: .ios, environment: .sandbox, foreground: { true },
        preferences: harness.defaults,
        transportFor: { $0 == first ? firstServer : nil }
    )
    await switched.reconnect()
    #expect(await firstServer.deletes == 2)
    #expect(await second.deletes == 0)
    #expect(harness.removals.accounts.isEmpty)
}

@Test @MainActor func restorationPromptsOnceInForeground() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    harness.center.determined = false
    await controller.refreshStatus()
    #expect(harness.center.prompts == 0)
    #expect(controller.state.capability == nil)
    await controller.reconnect()
    #expect(harness.center.prompts == 1)
    await controller.visitInbox()
    #expect(harness.center.prompts == 1)
    #expect(harness.center.registrations == 1)
    await controller.didRegister(Data([7]))
    await controller.didRegister(Data([7]))
    #expect(await harness.server.tokens == ["07"])
    controller.deactivate()
    await controller.didRegister(Data([8]))
    controller.registrationFailed(URLError(.cancelled))
    #expect(await harness.server.tokens == ["07"])
}

@Test @MainActor func pairingPromptsOnceAndRepairingKeepsOSPermission() async throws {
    for allowed in [false, true] {
        let harness = try ControllerHarness()
        let device = try DeviceId("test")
        harness.center.determined = false
        harness.center.allowed = allowed
        let unpaired = NotificationController(
            transport: PushFixture(snapshot([]), account: nil), center: harness.center,
            deviceId: device, platform: .ios, environment: .sandbox,
            foreground: { true }, preferences: harness.defaults
        )
        await unpaired.reconnect()
        #expect(harness.center.prompts == 0)
        await harness.controller.reconnect()
        #expect(harness.center.prompts == 1)
        await harness.controller.disconnect()
        #expect(harness.removals.accounts.isEmpty)
        let restored = NotificationController(
            transport: harness.server, center: harness.center, deviceId: device,
            platform: .ios, environment: .sandbox, foreground: { true },
            preferences: harness.defaults
        )
        await restored.reconnect()
        #expect(harness.center.prompts == 1)
        #expect(harness.center.soundUpgrades == 0)
        #expect(restored.state.permission == (allowed ? .authorized : .denied))
        #expect(harness.center.registrations == (allowed ? 2 : 0))
    }
}

@Test @MainActor func deniedPairRepairsWithoutAnotherPrompt() async throws {
    let harness = try ControllerHarness()
    harness.center.determined = false
    harness.center.allowed = false
    await harness.controller.reconnect()
    await harness.controller.reconnect()
    #expect(harness.controller.state.statusText == "Blocked by iOS")
    #expect(harness.center.prompts == 1)
    #expect(harness.center.registrations == 0)
    harness.center.allowed = true
    await harness.controller.reconnect()
    #expect(harness.center.prompts == 1)
    #expect(harness.center.registrations == 1)
    await harness.controller.didRegister(Data([7]))
    #expect(await harness.server.tokens == ["07"])
}

@Test @MainActor func backgroundPairDefersPromptUntilForeground() async throws {
    let harness = try ControllerHarness()
    harness.center.determined = false
    harness.center.foreground = false
    await harness.controller.reconnect()
    await harness.controller.visitInbox()
    #expect(harness.center.prompts == 0)
    #expect(harness.center.registrations == 0)
    harness.center.foreground = true
    await harness.controller.reconnect()
    #expect(harness.center.prompts == 1)
}
