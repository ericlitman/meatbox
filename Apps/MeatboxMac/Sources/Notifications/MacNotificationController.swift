import AppKit
import MeatboxCore
import Security
@preconcurrency import UserNotifications

@MainActor
final class MacNotificationController: NotificationController {
    private static var environment: PushEnvironment {
        signedEnvironment() ?? unsignedEnvironment
    }

    #if DEBUG
        private static let unsignedEnvironment = PushEnvironment.sandbox
    #else
        private static let unsignedEnvironment = PushEnvironment.production
    #endif

    private static func signedEnvironment() -> PushEnvironment? {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(
                  staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info
              ) == errSecSuccess,
              let signing = info as? [String: Any],
              let entitlements = signing[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              let value = entitlements["com.apple.developer.aps-environment"] as? String
        else { return nil }
        return PushEnvironment(apsEnvironment: value)
    }

    init?(
        transport: any PushInboxTransport, deviceId: DeviceId,
        transportFor: @escaping @MainActor (AccountId) -> (any PushInboxTransport)?
    ) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        let client = AppleNotificationCenter(UNUserNotificationCenter.current()) {
            NSApplication.shared.registerForRemoteNotifications()
        }
        super.init(transport: transport, center: client, deviceId: deviceId,
                   platform: .macos, environment: Self.environment, transportFor: transportFor)
        NotificationCenter.default.addObserver(
            self, selector: #selector(foreground(_:)),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(background(_:)),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(background(_:)),
            name: Notification.Name("com.apple.screenIsLocked"), object: nil
        )
        Task { await reconnect() }
    }

    @objc private func foreground(_: Notification) {
        Task {
            await resumeReview()
            await reconnect()
        }
    }

    @objc private func background(_: Notification) {
        Task { await suspendReview() }
    }
}
