import Foundation

struct PushRemovalRegistry {
    private let preferences: UserDefaults
    private let key: String
    private let deviceId: DeviceId

    init(preferences: UserDefaults, deviceId: DeviceId) {
        self.preferences = preferences
        self.deviceId = deviceId
        key = "notifications.removals.\(deviceId.stringValue)"
    }

    var accounts: [AccountId] {
        (preferences.stringArray(forKey: key) ?? []).compactMap { try? AccountId($0) }
    }

    func contains(_ account: AccountId) -> Bool {
        accounts.contains(account)
    }

    func insert(_ account: AccountId?) {
        guard let account, !contains(account) else { return }
        preferences.set(accounts.map(\.stringValue) + [account.stringValue], forKey: key)
    }

    func remove(_ account: AccountId?) {
        guard let account else { return }
        preferences.set(accounts.filter { $0 != account }.map(\.stringValue), forKey: key)
    }

    @MainActor
    func retry(
        excluding own: AccountId?, transportFor: (AccountId) -> (any PushInboxTransport)?,
        removed: (AccountId) -> Void
    ) async {
        for account in accounts where account != own {
            guard let transport = transportFor(account) else { continue }
            try? await transport.setActiveReview(nil, ttlSeconds: 120)
            if await (try? transport.deletePush(deviceId: deviceId)) != nil {
                remove(account)
                removed(account)
            }
        }
    }
}
