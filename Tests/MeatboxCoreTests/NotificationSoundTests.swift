import Foundation
@testable import MeatboxCore
import Testing
import UserNotifications

@Test @MainActor func foregroundSoundPreservesVisualPresentation() {
    #expect(AppleNotificationCenter.presentationOptions(soundsEnabled: false) == [.banner, .list])
    #expect(AppleNotificationCenter.presentationOptions(soundsEnabled: true)
        == [.banner, .list, .sound])
}

@Test @MainActor func soundPreferenceSurvivesRelaunchBeforeTokenArrival() async throws {
    let harness = try ControllerHarness()
    await harness.controller.setSoundsEnabled(false).value
    #expect(await harness.server.registrations.isEmpty)
    let restored = try NotificationController(
        transport: harness.server, center: harness.center, deviceId: DeviceId("test"),
        platform: .ios, environment: .sandbox, foreground: { true }, preferences: harness.defaults
    )
    #expect(!restored.state.soundsEnabled)
    await restored.reconnect()
    await restored.didRegister(Data([1]))
    await restored.setSoundsEnabled(true).value
    #expect(await harness.server.registrations.map(\.soundsEnabled) == [false, true])
}

@Test @MainActor func soundUpgradeWaitsForFullForegroundAuthorization() async throws {
    let harness = try ControllerHarness()
    let center = harness.center
    center.provisional = true
    await harness.controller.reconnect()
    center.provisional = false
    center.foreground = false
    await harness.controller.reconnect()
    #expect(center.soundUpgrades == 0)
    center.foreground = true
    await harness.controller.reconnect()
    #expect(center.soundUpgrades == 1)
    await harness.controller.reconnect()
    let restored = try NotificationController(
        transport: harness.server, center: center, deviceId: DeviceId("test"),
        platform: .ios, environment: .sandbox, foreground: { true }, preferences: harness.defaults
    )
    await restored.reconnect()
    #expect(center.soundUpgrades == 1)
    #expect(center.prompts == 0)
}
