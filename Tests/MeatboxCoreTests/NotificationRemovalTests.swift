import Foundation
@testable import MeatboxCore
import Testing

@Test @MainActor func repairingWithDeniedPermissionRemovesThisDevicesRegistration() async throws {
    let harness = try ControllerHarness()
    let account = harness.request.authority.recipientId
    await harness.register()
    await harness.controller.leaveAccount()
    let replacement = PushFixture(snapshot([harness.request]), account: account)
    let repaired = try NotificationController(
        transport: replacement, center: harness.center, deviceId: DeviceId("test"),
        platform: .ios, environment: .sandbox, foreground: { true },
        preferences: harness.defaults
    )
    harness.center.allowed = false
    await replacement.holdDeletes()
    let removal = Task { await repaired.reconnect() }
    await replacement.deleted(1)
    #expect(harness.removals.contains(account))
    await replacement.release()
    await removal.value
    await repaired.leaveAccount()
    #expect(await harness.server.deletes == 0)
    #expect(try await replacement.deletedDevices == [DeviceId("test")])
    #expect(await replacement.registrations.isEmpty)
    #expect(harness.removals.accounts.isEmpty)
}

@Test @MainActor func deniedRemovalAtPairingIsRetriedByTheNextLaunch() async throws {
    let harness = try ControllerHarness()
    let account = harness.request.authority.recipientId
    await harness.register()
    await harness.controller.leaveAccount()
    let offline = PushFixture(snapshot([harness.request]), account: account)
    await offline.failDeletes(true)
    let repaired = try NotificationController(
        transport: offline, center: harness.center, deviceId: DeviceId("test"),
        platform: .ios, environment: .sandbox, foreground: { true },
        preferences: harness.defaults
    )
    harness.center.allowed = false
    await repaired.reconnect()
    await repaired.leaveAccount()
    #expect(harness.removals.contains(account))
    let online = PushFixture(snapshot([harness.request]), account: account)
    let relaunched = try NotificationController(
        transport: online, center: harness.center, deviceId: DeviceId("test"),
        platform: .ios, environment: .sandbox, foreground: { true },
        preferences: harness.defaults
    )
    await relaunched.reconnect()
    #expect(try await online.deletedDevices == [DeviceId("test")])
    #expect(await online.registrations.isEmpty)
    #expect(harness.removals.accounts.isEmpty)
}

@Test @MainActor func leavingWaitsForAnInFlightRegistration() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await controller.reconnect()
    await harness.server.holdRegistrations()
    let registering = Task { await controller.didRegister(Data([1])) }
    while await harness.server.tokens.isEmpty {
        await Task.yield()
    }
    let leaving = Task { await controller.leaveAccount() }
    for _ in 0 ..< 10 {
        await Task.yield()
    }
    #expect(harness.center.badge == 1)
    await harness.server.release()
    await leaving.value
    #expect(harness.center.badge == 0)
    await registering.value
}

@Test @MainActor func repeatedForegroundChangesDuringRemovalUseLatestPermission() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.register()
    await harness.server.holdDeletes()
    harness.center.allowed = false
    let removal = Task { await controller.reconnect() }
    await harness.server.deleted(1)
    for allowed in [true, false, true] {
        harness.center.allowed = allowed
        await controller.reconnect()
    }
    #expect(controller.state.registration == .removalPending)
    #expect(harness.center.registrations == 1)
    await harness.server.release()
    await removal.value
    await harness.center.registered(2)
    await controller.didRegister(Data([1]))
    #expect(await harness.server.registrations.count == 2)
    #expect(controller.state.registration == .registered)
}

@Test @MainActor func apnsFailureAfterAFailedRegistrationOffersRetry() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.server.failRegistrations(true)
    await harness.register()
    #expect(controller.state.registration == .unavailable)
    await controller.reconnect()
    #expect(harness.center.registrations == 2)
    #expect(controller.state.registration == .registering)
    controller.registrationFailed(URLError(.notConnectedToInternet))
    #expect(controller.state.registration == .unavailable)
    #expect(controller.state.canRetry)
}

@Test @MainActor func denialDuringRemovalDropsTheQueuedRegistration() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.register()
    await harness.server.holdDeletes()
    harness.center.allowed = false
    let removal = Task { await controller.reconnect() }
    await harness.server.deleted(1)
    harness.center.allowed = true
    await controller.reconnect()
    await controller.didRegister(Data([2]))
    harness.center.allowed = false
    await controller.reconnect()
    await harness.server.release()
    await removal.value
    while await harness.server.refreshes < 3 {
        await Task.yield()
    }
    #expect(harness.center.registrations == 1)
    #expect(await harness.server.registrations.count == 1)
    #expect(await harness.server.deletes == 1)
    #expect(controller.state.registration == .disabled)
    #expect(harness.removals.accounts.isEmpty)
}

@Test @MainActor func quickReenableKeepsTheRegistrationFailure() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.register()
    await harness.server.holdDeletes()
    harness.center.allowed = false
    let removal = Task { await controller.reconnect() }
    await harness.server.deleted(1)
    harness.center.allowed = true
    await controller.reconnect()
    await harness.server.release()
    await removal.value
    await harness.center.registered(2)
    controller.registrationFailed(URLError(.notConnectedToInternet))
    #expect(controller.state.registration == .unavailable)
    #expect(controller.state.canRetry)
}

@Test @MainActor func retryReregistersATokenTheServerInvalidated() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.register()
    await harness.server.invalidateToken()
    await controller.reconnect()
    #expect(controller.state.canRetry)
    await controller.retry()
    #expect(harness.center.registrations == 2)
    await controller.didRegister(Data([1]))
    #expect(await harness.server.registrations.map(\.tokenRefreshed) == [true, true])
    #expect(controller.state.registration == .registered)
}

@Test @MainActor func returningFromSettingsDuringRemovalReconnects() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    harness.center.allowed = false
    await harness.server.holdDeletes()
    let removal = Task { await controller.reconnect() }
    await harness.server.deleted(1)
    #expect(controller.state.statusText == "Blocked by iOS")
    harness.center.allowed = true
    await controller.reconnect()
    await harness.server.release()
    await removal.value
    await harness.center.registered(1)
    #expect(controller.state.permission == .authorized)
    #expect(controller.state.registration == .registering)
}

@Test @MainActor func returningFromSettingsWhileReconnectRemovesReconnects() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.register()
    harness.center.allowed = false
    await harness.server.holdDeletes()
    let leaving = Task { await controller.reconnect() }
    await harness.server.deleted(1)
    harness.center.allowed = true
    await controller.reconnect()
    await harness.server.release()
    await leaving.value
    await harness.center.registered(2)
    #expect(controller.state.permission == .authorized)
    #expect(controller.state.registration == .registering)
}

@Test @MainActor func foregroundRetryAfterAFailedRegistrationResendsTheSameToken() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.server.failRegistrations(true)
    await harness.register()
    #expect(controller.state.registration == .unavailable)
    await harness.server.failRegistrations(false)
    await controller.reconnect()
    #expect(harness.center.registrations == 2)
    await controller.didRegister(Data([1]))
    #expect(await harness.server.registrations.count == 2)
    #expect(controller.state.registration == .registered)
}

@Test @MainActor func reauthorizationDuringRemovalKeepsTheRegistration() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.register()
    await harness.server.holdDeletes()
    harness.center.allowed = false
    let removal = Task { await controller.reconnect() }
    await harness.server.deleted(1)
    harness.center.allowed = true
    await controller.reconnect()
    await harness.server.release()
    await removal.value
    await harness.center.registered(2)
    await controller.didRegister(Data([1]))
    #expect(await harness.server.deletes == 1)
    #expect(controller.state.permission == .authorized)
    #expect(controller.state.registration == .registered)
}

@Test @MainActor func denialAfterReauthorizingDuringBadgeClearDeletesAgain() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.register()
    harness.center.holdingBadges = true
    harness.center.allowed = false
    let removal = Task { await controller.reconnect() }
    while harness.center.heldBadge == nil {
        await Task.yield()
    }
    harness.center.allowed = true
    await controller.reconnect()
    #expect(harness.center.registrations == 1)
    harness.center.releaseBadge()
    await removal.value
    await harness.center.registered(2)
    await controller.didRegister(Data([1]))
    #expect(await harness.server.registrations.count == 2)
    harness.center.allowed = false
    await controller.reconnect()
    await harness.server.deleted(2)
    #expect(controller.state.registration == .disabled)
}

@Test @MainActor func removedAccountKeepsItsCredentialUntilOfflineRemovalSucceeds() async throws {
    let harness = try ControllerHarness()
    let first = harness.request.authority.recipientId
    let credentials = InMemoryCredentialStore()
    credentials.setToken("token", for: first)
    let sessions = AccountSessionManager(
        root: URL.temporaryDirectory.appending(component: UUID().uuidString),
        credentials: credentials, preferences: harness.defaults
    )
    let endpoint = try #require(URL(string: "http://127.0.0.1:7420"))
    await harness.register()
    await harness.server.failDeletes(true)
    try sessions.retire(ServerAccount(id: first, name: "First", endpoint: endpoint, key: "key"),
                        device: DeviceId("test"))
    await harness.controller.disconnect()
    #expect(credentials.token(for: first) == "token")
    await harness.server.failDeletes(false)
    let firstServer = harness.server
    let switched = try NotificationController(
        transport: PushFixture(snapshot([]), account: AccountId("second")),
        center: harness.center, deviceId: DeviceId("test"), platform: .ios,
        environment: .sandbox, foreground: { true }, preferences: harness.defaults,
        transportFor: { id in sessions.retired.contains { $0.id == id } ? firstServer : nil },
        pushRemoved: { try? sessions.forget($0) }
    )
    await switched.reconnect()
    #expect(await firstServer.deletes == 2)
    #expect(harness.removals.accounts.isEmpty)
    #expect(credentials.token(for: first) == nil)
}

@Test @MainActor func lastAccountRemovedOfflineIsRetriedWithoutAController() async throws {
    let harness = try ControllerHarness()
    let account = harness.request.authority.recipientId
    let credentials = InMemoryCredentialStore()
    credentials.setToken("token", for: account)
    let sessions = AccountSessionManager(
        root: URL.temporaryDirectory.appending(component: UUID().uuidString),
        credentials: credentials, preferences: harness.defaults
    )
    let endpoint = try #require(URL(string: "http://127.0.0.1:7420"))
    await harness.register()
    await harness.server.failDeletes(true)
    try sessions.retire(ServerAccount(id: account, name: "Only", endpoint: endpoint, key: "key"),
                        device: DeviceId("test"))
    await harness.controller.disconnect()
    #expect(credentials.token(for: account) == "token")
    await harness.server.failDeletes(false)
    let server = harness.server
    harness.defaults.set("test", forKey: "notifications.deviceId")
    await NotificationController.retryRemovals(
        preferences: harness.defaults,
        transportFor: { id in sessions.retired.contains { $0.id == id } ? server : nil },
        removed: { try? sessions.forget($0) }
    )
    #expect(await server.deletes == 2)
    #expect(harness.removals.accounts.isEmpty)
    #expect(credentials.token(for: account) == nil)
    #expect(sessions.retired.isEmpty)
}
