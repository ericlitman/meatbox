import MeatboxCore
import UIKit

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
        client: AppleNotificationCenter, transport: any PushInboxTransport, deviceId: DeviceId,
        transportFor: @escaping @MainActor (AccountId) -> (any PushInboxTransport)?,
        store: InboxStore?, refreshInbox: (@MainActor (NotificationEvent?) async -> Bool)? = nil
    ) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        super.init(transport: transport, center: client, deviceId: deviceId,
                   platform: .ios, environment: Self.environment,
                   foreground: { UIApplication.shared.applicationState == .active },
                   transportFor: transportFor,
                   store: store, refreshInbox: refreshInbox)
        let backgroundEvents = [
            UIApplication.didEnterBackgroundNotification,
            UIApplication.protectedDataWillBecomeUnavailableNotification,
        ]
        for name in backgroundEvents {
            NotificationCenter.default.addObserver(
                self, selector: #selector(background(_:)), name: name, object: nil
            )
        }
    }

    @objc private func background(_: Notification) {
        Task { await suspendReview() }
    }
}
