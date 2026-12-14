import MeatboxCore
import UIKit
@preconcurrency import UserNotifications

@MainActor
final class IOSNotificationController: NotificationController {
    private static var environment: PushEnvironment {
        provisionedEnvironment() ?? unsignedEnvironment
    }

    private static func provisionedEnvironment() -> PushEnvironment? {
        guard let file = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let profile = try? Data(contentsOf: file),
              let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8),
                                      in: start.lowerBound ..< profile.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: profile[start.lowerBound ..< end.upperBound], format: nil
              ) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let value = entitlements["aps-environment"] as? String
        else { return nil }
        return PushEnvironment(apsEnvironment: value)
    }

    #if DEBUG
        private static let unsignedEnvironment = PushEnvironment.sandbox
    #else
        private static let unsignedEnvironment = PushEnvironment.production
    #endif

    init?(
        transport: any PushInboxTransport, deviceId: DeviceId,
        transportFor: @escaping @MainActor (AccountId) -> (any PushInboxTransport)?
    ) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        let client = AppleNotificationCenter(UNUserNotificationCenter.current()) {
            UIApplication.shared.registerForRemoteNotifications()
        }
        super.init(transport: transport, center: client, deviceId: deviceId,
                   platform: .ios, environment: Self.environment, transportFor: transportFor)
        NotificationCenter.default.addObserver(
            self, selector: #selector(foreground(_:)),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        let backgroundEvents = [
            UIApplication.didEnterBackgroundNotification,
            UIApplication.protectedDataWillBecomeUnavailableNotification,
        ]
        for name in backgroundEvents {
            NotificationCenter.default.addObserver(
                self, selector: #selector(background(_:)), name: name, object: nil
            )
        }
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
