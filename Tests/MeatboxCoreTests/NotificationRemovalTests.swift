import Foundation
@testable import MeatboxCore
import Testing

@Test @MainActor func repairingWithAlertsOffRemovesThisDevicesRegistration() async throws {
    let harness = try ControllerHarness()
    let account = harness.request.authority.recipientId
    await harness.enable()
    await harness.controller.leaveAccount()
    let replacement = PushFixture(snapshot([harness.request]), account: account)
    let repaired = try NotificationController(
        transport: replacement, center: harness.center, deviceId: DeviceId("test"),
        platform: .ios, environment: .sandbox, preferences: harness.defaults
    )
    await repaired.paired(enabled: false, foreground: true)
    #expect(harness.removals.contains(account))
    #expect(try !NotificationController.preference(account: account, device: DeviceId("test"),
                                                   defaults: harness.defaults))
    await replacement.deleted(1)
    await repaired.leaveAccount()
    #expect(await harness.server.deletes == 0)
    #expect(try await replacement.deletedDevices == [DeviceId("test")])
    #expect(await replacement.registrations.isEmpty)
    #expect(harness.removals.accounts.isEmpty)
}

@Test @MainActor func optOutAtPairingIsRetriedByTheNextLaunch() async throws {
    let harness = try ControllerHarness()
    let account = harness.request.authority.recipientId
    await harness.enable()
    await harness.controller.leaveAccount()
    let offline = PushFixture(snapshot([harness.request]), account: account)
    await offline.failDeletes(true)
    let repaired = try NotificationController(
        transport: offline, center: harness.center, deviceId: DeviceId("test"),
        platform: .ios, environment: .sandbox, preferences: harness.defaults
    )
    await repaired.paired(enabled: false, foreground: true)
    await offline.deleted(1)
    await repaired.leaveAccount()
    #expect(harness.removals.contains(account))
    let online = PushFixture(snapshot([harness.request]), account: account)
    let relaunched = try NotificationController(
        transport: online, center: harness.center, deviceId: DeviceId("test"),
        platform: .ios, environment: .sandbox, preferences: harness.defaults
    )
    await relaunched.reconnect()
    #expect(try await online.deletedDevices == [DeviceId("test")])
    #expect(await online.registrations.isEmpty)
    #expect(harness.removals.accounts.isEmpty)
}

@Test @MainActor func leavingWaitsForAnInFlightRegistration() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await controller.setEnabled(true)
    await harness.server.holdRegistrations()
    let registering = Task { await controller.didRegister(Data([1])) }
    while await harness.server.tokens.isEmpty {
        await Task.yield()
    }
    let leaving = Task { await controller.leaveAccount() }
    for _ in 0 ..< 10 {
        await Task.yield()
    }
    #expect(harness.center.badge == nil)
    await harness.server.release()
    await leaving.value
    #expect(harness.center.badge == 0)
    await registering.value
}

@Test @MainActor func rapidToggleBehindAHeldOptOutRegistersAgain() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.enable()
    await harness.server.holdDeletes()
    let off = Task { await controller.setEnabled(false) }
    await harness.server.deleted(1)
    await controller.setEnabled(true)
    let queued = Task { await controller.didRegister(Data([1])) }
    let offAgain = Task { await controller.setEnabled(false) }
    while controller.state.enabled {
        await Task.yield()
    }
    #expect(controller.state.registration == .disabled)
    await controller.setEnabled(true)
    #expect(harness.center.registrations == 3)
    #expect(controller.state.registration == .registering)
    await harness.server.release()
    await off.value
    await queued.value
    await offAgain.value
    await controller.didRegister(Data([1]))
    #expect(await harness.server.registrations.count == 2)
    #expect(controller.state.registration == .registered)
}

@Test @MainActor func apnsFailureAfterAFailedRegistrationOffersRetry() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.server.failRegistrations(true)
    await harness.enable()
    #expect(controller.state.registration == .unavailable)
    await controller.reconnect()
    #expect(harness.center.registrations == 2)
    #expect(controller.state.registration == .registering)
    controller.registrationFailed(URLError(.notConnectedToInternet))
    #expect(controller.state.registration == .unavailable)
    #expect(controller.state.canRetry)
}

@Test @MainActor func secondOptOutDuringRemovalDropsTheQueuedRegistration() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.enable()
    await harness.server.holdDeletes()
    let off = Task { await controller.setEnabled(false) }
    while await harness.server.deletes == 0 {
        await Task.yield()
    }
    await controller.setEnabled(true)
    let registering = Task { await controller.didRegister(Data([1])) }
    await Task.yield()
    let offAgain = Task { await controller.setEnabled(false) }
    while controller.state.enabled {
        await Task.yield()
    }
    await harness.server.release()
    await registering.value
    await offAgain.value
    await off.value
    #expect(await harness.server.registrations.count == 1)
    #expect(await harness.server.deletes == 2)
    #expect(controller.state.registration == .disabled)
    #expect(harness.removals.accounts.isEmpty)
}

@Test @MainActor func quickReenableKeepsTheRegistrationFailure() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.enable()
    await harness.server.holdDeletes()
    let off = Task { await controller.setEnabled(false) }
    while await harness.server.deletes == 0 {
        await Task.yield()
    }
    await controller.setEnabled(true)
    await harness.server.release()
    await off.value
    controller.registrationFailed(URLError(.notConnectedToInternet))
    #expect(controller.state.registration == .unavailable)
    #expect(controller.state.canRetry)
}

@Test @MainActor func retryReregistersATokenTheServerInvalidated() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.enable()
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
    await controller.setEnabled(true)
    while await harness.server.deletes == 0 {
        await Task.yield()
    }
    #expect(controller.state.statusText == "Blocked by iOS")
    harness.center.allowed = true
    await controller.reconnect()
    await harness.server.release()
    await harness.center.registered(1)
    #expect(controller.state.permission == .authorized)
    #expect(controller.state.registration == .registering)
}

@Test @MainActor func returningFromSettingsWhileReconnectRemovesReconnects() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.enable()
    harness.center.allowed = false
    await harness.server.holdDeletes()
    let leaving = Task { await controller.reconnect() }
    while await harness.server.deletes == 0 {
        await Task.yield()
    }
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
    await harness.enable()
    #expect(controller.state.registration == .unavailable)
    await harness.server.failRegistrations(false)
    await controller.reconnect()
    #expect(harness.center.registrations == 2)
    await controller.didRegister(Data([1]))
    #expect(await harness.server.registrations.count == 2)
    #expect(controller.state.registration == .registered)
}

@Test @MainActor func reenablingDuringAHeldOptOutKeepsTheRegistration() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.enable()
    await harness.server.holdDeletes()
    let off = Task { await controller.setEnabled(false) }
    while await harness.server.deletes == 0 {
        await Task.yield()
    }
    await controller.setEnabled(true)
    let offAgain = Task { await controller.setEnabled(false) }
    while controller.state.enabled {
        await Task.yield()
    }
    await controller.setEnabled(true)
    await harness.server.release()
    await off.value
    await offAgain.value
    await controller.didRegister(Data([1]))
    #expect(await harness.server.deletes == 1)
    #expect(controller.state.enabled)
    #expect(controller.state.registration == .registered)
}

@Test @MainActor func optOutAfterReregisteringDuringBadgeClearDeletesAgain() async throws {
    let harness = try ControllerHarness()
    let controller = harness.controller
    await harness.enable()
    harness.center.holdingBadges = true
    let off = Task { await controller.setEnabled(false) }
    while harness.center.heldBadge == nil {
        await Task.yield()
    }
    await controller.setEnabled(true)
    await controller.didRegister(Data([1]))
    #expect(await harness.server.registrations.count == 2)
    let offAgain = Task { await controller.setEnabled(false) }
    while controller.state.enabled {
        await Task.yield()
    }
    harness.center.releaseBadge()
    await off.value
    await offAgain.value
    #expect(await harness.server.deletes == 2)
    #expect(controller.state.registration == .disabled)
}
