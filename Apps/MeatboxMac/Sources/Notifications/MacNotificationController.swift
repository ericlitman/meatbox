import AppKit
import MeatboxCore
@preconcurrency import UserNotifications

@MainActor
final class MacNotificationController: NotificationController {
    #if DEBUG
        private static let environment = PushEnvironment.sandbox
    #else
        private static let environment = PushEnvironment.production
    #endif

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
        Task { await reconnect() }
    }

    @objc private func background(_: Notification) {
        Task { await setActiveReview(nil) }
    }
}
