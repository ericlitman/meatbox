import Foundation
@preconcurrency import UserNotifications

@MainActor
public protocol NotificationCenterClient: AnyObject {
    func attach(_ controller: NotificationController)
    func permission(request: Bool) async -> NotificationPermission
    func register()
    func setBadge(_ count: Int) async
    func delivered() async -> [String: NotificationEvent]
    func remove(_ identifiers: [String])
    func present(_ alert: NotificationAlert) async
}

@MainActor
public final class AppleNotificationCenter: NSObject, NotificationCenterClient {
    private let center: UNUserNotificationCenter
    private let startRegistration: @MainActor () -> Void
    private let received: @MainActor (NotificationEvent) async -> Bool
    private weak var controller: NotificationController?
    private var launchTaps: [NotificationEvent] = []
    private var generation = 0
    private var registering: Int?

    public init(
        _ center: UNUserNotificationCenter, register: @escaping @MainActor () -> Void,
        received: @escaping @MainActor (NotificationEvent) async -> Bool
    ) {
        self.center = center
        startRegistration = register
        self.received = received
        super.init()
        center.delegate = self
    }

    public func attach(_ controller: NotificationController) {
        generation += 1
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
        guard registering == nil else { return }
        registering = generation
        startRegistration()
    }

    private func recipient() -> NotificationController? {
        let owner = registering
        registering = nil
        guard let owner, owner != generation else { return controller }
        if controller?.state.registration == .registering {
            register()
        }
        return nil
    }

    public func registered(_ token: Data) {
        guard let target = recipient() else { return }
        Task { await target.didRegister(token) }
    }

    public func failed(_ error: any Error) {
        recipient()?.registrationFailed(error)
    }

    public func permission(request: Bool) async -> NotificationPermission {
        if request, await center.notificationSettings().authorizationStatus == .notDetermined {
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
        content.body = alert.body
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
    private func presentRemotePush(
        _ event: NotificationEvent, title: String, body: String
    ) async -> Bool {
        guard let current = controller, current.accepts(event) else { return false }
        let refreshed = await received(event)
        guard refreshed, controller === current, current.accepts(event) else { return false }
        return await current.foregroundPush(event, title: title, body: body)
    }

    public nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let content = notification.request.content
        guard let event = NotificationEvent(userInfo: content.userInfo) else { return [] }
        if notification.request.trigger is UNPushNotificationTrigger {
            guard await presentRemotePush(event, title: content.title, body: content.body)
            else { return [] }
        } else if await controller?.accepts(event) != true {
            return []
        }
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
