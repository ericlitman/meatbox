import Foundation
@testable import MeatboxCore
import Testing

@Test @MainActor func repairingWithAlertsOffRemovesTheReplacedCredential() async throws {
    let harness = try ControllerHarness()
    let account = harness.request.authority.recipientId
    await harness.enable()
    await harness.controller.disconnect()
    let replacement = PushFixture(snapshot([harness.request]), account: account)
    let repaired = try NotificationController(
        transport: replacement, center: harness.center, deviceId: DeviceId("test"),
        platform: .ios, environment: .sandbox, preferences: harness.defaults
    )
    await repaired.paired(enabled: false, foreground: true)
    while await replacement.deletes == 0 {
        await Task.yield()
    }
    #expect(await harness.server.deletes == 1)
    #expect(await replacement.registrations.isEmpty)
    #expect(harness.removals.accounts.isEmpty)
    #expect(try !NotificationController.preference(account: account, device: DeviceId("test"),
                                                   defaults: harness.defaults))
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
    for _ in 0 ..< 1000 where harness.center.registrations == 0 {
        await Task.yield()
    }
    #expect(harness.center.registrations == 1)
    #expect(controller.state.permission == .authorized)
    #expect(controller.state.registration == .registering)
}
