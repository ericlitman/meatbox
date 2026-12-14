import Foundation
@testable import MeatboxCore
import Testing

@MainActor
private struct ControllerHarness {
    let request: DecisionRequest
    let server: PushFixture
    let center = NotificationFixture()
    let defaults: UserDefaults
    let key: String
    let controller: NotificationController

    init(_ requests: [DecisionRequest] = [], cursor: UInt64 = 1) throws {
        request = try mixedRequests()[1]
        let account = request.authority.recipientId
        server = PushFixture(snapshot(requests.isEmpty ? [request] : requests, cursor: cursor),
                             account: account)
        let name = UUID().uuidString
        defaults = try #require(UserDefaults(suiteName: name))
        key = "notifications.\(account.stringValue).test"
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
    #expect(harness.defaults.bool(forKey: harness.key + ".removing"))
    #expect(controller.state.registration == .removalPending)
    await harness.server.failDeletes(false)
    await controller.reconnect()
    #expect(await harness.server.deletes == 2)
    #expect(!harness.defaults.bool(forKey: harness.key + ".removing"))
}

@Test @MainActor func offlineDisconnectRetriesServerRemoval() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.enable()
    await harness.server.failDeletes(true)
    await controller.disconnect()
    #expect(controller.state.registration == .removalPending)
    #expect(!harness.defaults.bool(forKey: harness.key))
    await harness.server.failDeletes(false)
    await controller.reconnect()
    #expect(await harness.server.deletes == 2)
    #expect(controller.state.registration == .disabled)
    #expect(!harness.defaults.bool(forKey: harness.key + ".removing"))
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
    try cache.reset(snapshot([open], cursor: 3), account: account)
    let reopened = NotificationEvent(request: open, eventSeq: 3)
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
    #expect(controller.route == .receipt(event.requestId))
    await harness.server.release()
    await slow.value
    #expect(controller.route == .receipt(event.requestId))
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
    let generic = NotificationEvent(request: harness.request, eventSeq: 2)
    #expect(await controller.foregroundPush(generic, title: "Meatbox",
                                            body: "New decision waiting"))
    #expect(harness.center.alerts.count == 1)
}
