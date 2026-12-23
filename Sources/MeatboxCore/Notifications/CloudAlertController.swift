import Foundation
@preconcurrency import UserNotifications

@MainActor
public final class CloudAlertController {
    private let store: CloudKitAlertStore?
    private let center: UNUserNotificationCenter
    private let register: @MainActor () -> Void
    public private(set) var availability = CloudAlertAvailability.notConfigured
    private var account: AccountId?

    public init(
        center: UNUserNotificationCenter = .current(),
        register: @escaping @MainActor () -> Void = {}
    ) {
        store = CloudKitAlertStore()
        self.center = center
        self.register = register
    }

    public var configured: Bool {
        store != nil
    }

    public func start() async {
        guard let store else { return }
        guard await store.accountAvailable() else {
            availability = .unavailable
            return
        }
        availability = .available
        _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        register()
        await store.registerPhone(account: account)
    }

    public func setAccount(_ account: AccountId?) {
        self.account = account
        guard let store else { return }
        Task { await store.registerPhone(account: account) }
    }

    public func sync(_ cache: InboxCache, account: AccountId) {
        guard let store else { return }
        Task { await store.sync(account: account, cache: cache) }
    }

    public func removeSettled(for account: AccountId) async {
        guard let store else { return }
        let settled = await store.settledRequestIDs(for: account)
        guard !settled.isEmpty else { return }
        let delivered = await center.deliveredNotifications()
        let identifiers = delivered.compactMap { notification -> String? in
            guard let event = NotificationEvent(userInfo: notification.request.content.userInfo),
                  event.accountId == account, settled.contains(event.requestId)
            else { return nil }
            return notification.request.identifier
        }
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }
}
