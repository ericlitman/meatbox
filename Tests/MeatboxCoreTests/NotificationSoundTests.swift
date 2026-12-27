#if os(macOS)
    import AppKit
    import UniformTypeIdentifiers
#endif
import Foundation
@testable import MeatboxCore
import Testing
import UserNotifications

#if os(macOS)
    @Test func macOSAlertSoundResolvesInAppBundle() throws {
        #expect(NotificationSound.alert == "paper.aiff")
        let ext = URL(fileURLWithPath: NotificationSound.alert).pathExtension
        let soundType = try #require(UTType(filenameExtension: ext))
        let accepted = NSSound.soundUnfilteredTypes.compactMap { UTType($0) }
        #expect(accepted.contains { soundType.conforms(to: $0) })

        let repositoryRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = repositoryRoot.appending(path: "Apps/Sounds/\(NotificationSound.alert)")
        let appURL = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString).appending(path: "MeatboxTest.app")
        let resourcesURL = appURL.appending(path: "Contents/Resources")
        try FileManager.default.createDirectory(at: resourcesURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: appURL.deletingLastPathComponent()) }

        let infoURL = appURL.appending(path: "Contents/Info.plist")
        let info: NSDictionary = [
            "CFBundleIdentifier": "com.meatbox.test",
            "CFBundlePackageType": "APPL",
        ]
        try info.write(to: infoURL)
        let destination = resourcesURL.appending(path: NotificationSound.alert)
        try FileManager.default.copyItem(at: source, to: destination)

        let bundle = try #require(Bundle(url: appURL))
        let resolved = try #require(bundle.path(forSoundResource: NotificationSound.alert))
        #expect(URL(fileURLWithPath: resolved).standardizedFileURL == destination
            .standardizedFileURL)
    }
#endif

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

private struct SoundUpgrade {
    struct Failure: Error {}

    let status: UNAuthorizationStatus
    let sound: UNNotificationSetting
    let response: Result<Bool, any Error>
    let authorized: Bool
}

@Test(arguments: [
    SoundUpgrade(status: .authorized, sound: .disabled, response: .success(false),
                 authorized: false),
    SoundUpgrade(status: .authorized, sound: .disabled, response: .failure(SoundUpgrade.Failure()),
                 authorized: false),
    SoundUpgrade(status: .authorized, sound: .disabled, response: .success(true), authorized: true),
    SoundUpgrade(status: .authorized, sound: .enabled, response: .success(false), authorized: true),
    SoundUpgrade(status: .denied, sound: .enabled, response: .success(true), authorized: false),
]) @MainActor private func soundUpgradeNeedsAGrant(_ upgrade: SoundUpgrade) async {
    let authorized = await AppleNotificationCenter.soundAuthorized(
        upgrade.status, sound: upgrade.sound
    ) { try upgrade.response.get() }
    #expect(authorized == upgrade.authorized)
}
