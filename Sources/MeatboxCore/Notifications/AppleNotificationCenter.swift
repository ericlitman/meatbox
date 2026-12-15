import Foundation
@preconcurrency import UserNotifications

@MainActor
public final class AppleNotificationCenter: NSObject, NotificationCenterClient {
    public var foregroundPresentation: ((NotificationEvent) -> Bool)?
    private let center: UNUserNotificationCenter
    private let startRegistration: @MainActor () -> Void
    private weak var controller: NotificationController?
    private var launchTaps: [NotificationEvent] = []

    public init(_ center: UNUserNotificationCenter, register: @escaping @MainActor () -> Void) {
        self.center = center
        startRegistration = register
        super.init()
        center.delegate = self
    }

    public func attach(_ controller: NotificationController) {
        self.controller = controller
        let taps = launchTaps
        launchTaps.removeAll()
        Task {
            for tap in taps {
                await controller.tapped(tap)
            }
        }
    }

    private func deliver(_ tap: NotificationEvent) async {
        guard let controller else { return launchTaps.append(tap) }
        await controller.tapped(tap)
    }

    public func register() {
        startRegistration()
    }

    public func permission(request: Bool) async -> NotificationPermission {
        if request {
            _ = try? await center.requestAuthorization(options: [.alert, .badge])
        }
        switch await center.notificationSettings().authorizationStatus {
        case .authorized: return .authorized
        case .provisional: return .provisional
        case .notDetermined: return .undetermined
        default: return .denied
        }
    }

    public func setBadge(_ count: Int) async {
        try? await center.setBadgeCount(count)
    }

    public func delivered() async -> [String: NotificationEvent] {
        var events: [String: NotificationEvent] = [:]
        for notification in await center.deliveredNotifications() {
            let request = notification.request
            events[request.identifier] = NotificationEvent(userInfo: request.content.userInfo)
        }
        return events
    }

    public func remove(_ identifiers: [String]) {
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    public func present(_ alert: NotificationAlert) async {
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body ?? ""
        content.interruptionLevel = .active
        guard let data = try? JSONEncoder().encode(alert.event),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        content.userInfo = info
        let event = alert.event
        let key = "\(event.accountId.stringValue)/\(event.requestId.stringValue)"
        try? await center.add(UNNotificationRequest(
            identifier: key,
            content: content,
            trigger: nil
        ))
    }
}

extension AppleNotificationCenter: UNUserNotificationCenterDelegate {
    private func presentInApp(_ event: NotificationEvent) -> Bool {
        foregroundPresentation?(event) == true
    }

    public nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let content = notification.request.content
        guard let event = NotificationEvent(userInfo: content.userInfo) else { return [] }
        if notification.request.trigger is UNPushNotificationTrigger {
            let (title, body) = (content.title, content.body)
            guard await controller?.foregroundPush(event, title: title, body: body) == true
            else { return [] }
        }
        #if os(macOS)
            let settings = await center.notificationSettings()
            let allowed = settings.authorizationStatus == .authorized && settings
                .alertSetting == .enabled
            if allowed, settings.alertStyle != .none, await presentInApp(event) {
                return [.list]
            }
        #endif
        return [.banner, .list]
    }

    public nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let event = NotificationEvent(userInfo: response.notification.request.content
                  .userInfo)
        else { return }
        await deliver(event)
    }
}
