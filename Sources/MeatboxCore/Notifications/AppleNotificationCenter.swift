import Foundation
@preconcurrency import UserNotifications

@MainActor
public protocol NotificationCenterClient: AnyObject {
    func attach(_ controller: NotificationController)
    func permission(request: Bool) async -> NotificationPermission
    func upgradeSoundAuthorization() async -> Bool
    func register()
    func setBadge(_ count: Int) async
    func delivered() async -> [String: NotificationEvent]
    func remove(_ identifiers: [String])
    func present(_ alert: NotificationAlert) async -> Bool
}

@MainActor
public final class AppleNotificationCenter: NSObject, NotificationCenterClient {
    private let center: UNUserNotificationCenter
    private let startRegistration: @MainActor () -> Void
    private weak var controller: NotificationController?
    private var launchTaps: [NotificationEvent] = []
    private var generation = 0
    private var registering: Int?

    public init(
        _ center: UNUserNotificationCenter, register: @escaping @MainActor () -> Void
    ) {
        self.center = center
        startRegistration = register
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
            _ = try? await center.requestAuthorization(options: [.alert, .badge, .sound])
        }
        switch await center.notificationSettings().authorizationStatus {
        case .authorized: return .authorized
        case .provisional: return .provisional
        case .notDetermined: return .undetermined
        default: return .denied
        }
    }

    public func upgradeSoundAuthorization() async -> Bool {
        let settings = await center.notificationSettings()
        return await Self.soundAuthorized(
            settings.authorizationStatus, sound: settings.soundSetting
        ) { try await center.requestAuthorization(options: [.alert, .badge, .sound]) }
    }

    static func soundAuthorized(
        _ status: UNAuthorizationStatus, sound: UNNotificationSetting,
        request: () async throws -> Bool
    ) async -> Bool {
        guard status == .authorized else { return false }
        if sound == .enabled {
            return true
        }
        return await (try? request()) ?? false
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

    public func present(_ alert: NotificationAlert) async -> Bool {
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        content.interruptionLevel = .active
        if alert.sound {
            let name = UNNotificationSoundName(NotificationSound.alert)
            content.sound = UNNotificationSound(named: name)
        }
        guard let data = try? JSONEncoder().encode(alert.event),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        content.userInfo = info
        let event = alert.event
        let key = "\(event.accountId.stringValue)/\(event.requestId.stringValue)"
        do {
            try await center.add(UNNotificationRequest(
                identifier: key,
                content: content,
                trigger: nil
            ))
            return true
        } catch { return false }
    }
}

extension AppleNotificationCenter: UNUserNotificationCenterDelegate {
    private enum Source {
        case local, server, cloud

        init(_ request: UNNotificationRequest) {
            if CloudKitAlerts.recordName(from: request.content.userInfo) != nil {
                self = .cloud
            } else {
                self = request.trigger is UNPushNotificationTrigger ? .server : .local
            }
        }
    }

    static func presentationOptions(soundsEnabled: Bool) -> UNNotificationPresentationOptions {
        soundsEnabled ? [.banner, .list, .sound] : [.banner, .list]
    }

    private func presentationOptions(
        for event: NotificationEvent?, projectId: ProjectId?, title: String, body: String,
        source: Source
    ) async -> UNNotificationPresentationOptions {
        guard let controller, let event else {
            guard source == .cloud else { return [] }
            return Self.presentationOptions(
                soundsEnabled: controller?.state.soundsEnabled ?? true
            )
        }
        let presents = switch source {
        case .local: controller.accepts(event)
        case .server: await controller.receiveForegroundPush(event, title: title, body: body)
        case .cloud: await controller.receiveCloudAlert(event, projectId: projectId,
                                                        title: title, body: body)
        }
        guard presents else { return [] }
        return Self.presentationOptions(soundsEnabled: controller.state.soundsEnabled)
    }

    /// UIKit aborts unless these handlers complete on the main thread, and the async
    /// delegate methods complete off it.
    public nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler:
        @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let content = notification.request.content
        let event = NotificationEvent(userInfo: content.userInfo)
        let projectId = CloudAlertEvent(userInfo: content.userInfo)?.projectId
        let (title, body) = (content.title, content.body)
        let source = Source(notification.request)
        nonisolated(unsafe) let complete = completionHandler
        Task { @MainActor in
            if source != .local, title.isEmpty, body.isEmpty {
                return complete([])
            }
            await complete(presentationOptions(for: event, projectId: projectId, title: title,
                                               body: body, source: source))
        }
    }

    public nonisolated func userNotificationCenter(
        _: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let event = response.actionIdentifier == UNNotificationDefaultActionIdentifier
            ? NotificationEvent(userInfo: response.notification.request.content.userInfo) : nil
        nonisolated(unsafe) let complete = completionHandler
        Task { @MainActor in
            if let event {
                await deliver(event)
            }
            complete()
        }
    }
}
