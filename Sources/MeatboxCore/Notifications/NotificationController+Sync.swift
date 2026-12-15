import Foundation

public extension NotificationController {
    func refreshedCache() async -> InboxCache? {
        guard let account = activeAccountId, let snapshot = try? await transport.snapshot(),
              account == activeAccountId else { return nil }
        var refreshed = cache
        guard snapshot.cursor >= (cache.cursor ?? 0),
              (try? refreshed.reset(snapshot, account: account)) != nil else { return nil }
        return refreshed
    }

    func reconcile(_ current: InboxCache, freshness: SyncFreshness) async {
        guard let account = activeAccountId, freshness == .live, current.cursor != nil,
              (current.cursor ?? 0) >= (cache.cursor ?? 0),
              current.requests.values.allSatisfy({ $0.authority.recipientId == account })
        else { return }
        cache = current
        let delivered = await center.delivered()
        guard account == activeAccountId else { return }
        for event in delivered.values where event.accountId == account {
            policy.observe(event)
            state.clientObservedAt = Date()
        }
        let changes = NotificationPolicyEngine.reconciliation(
            cache: cache, freshness: freshness, accountId: account, delivered: delivered
        )
        center.remove(changes.remove)
        if let count = changes.badge {
            await center.setBadge(state.enabled ? count : 0)
        }
    }

    func foregroundSync(_ change: SyncChange, cache current: InboxCache) async {
        guard let account = activeAccountId else { return }
        await reconcile(current, freshness: .live)
        guard account == activeAccountId, let event = NotificationEvent(change: change),
              let alert = policy.alert(for: event, activeAccountId: account,
                                       cache: cache, state: state) else { return }
        await center.present(alert)
    }

    internal func foregroundPush(
        _ event: NotificationEvent, title: String, body: String
    ) async -> Bool {
        guard let account = activeAccountId, event.accountId == account,
              let refreshed = await refreshedCache(),
              activeAccountId == account else { return false }
        await reconcile(refreshed, freshness: .live)
        guard activeAccountId == account,
              let alert = policy.alert(for: event, activeAccountId: account,
                                       cache: cache, state: state) else { return false }
        if alert.title == title, alert.body ?? "" == body {
            return true
        }
        await center.present(alert)
        return false
    }

    func tapped(_ event: NotificationEvent) async {
        tapGeneration += 1
        let generation = tapGeneration
        if event.accountId == activeAccountId {
            policy.observe(event)
            state.clientObservedAt = Date()
        }
        let result = await NotificationRouteResolver.resolve(
            event, transport: transport, activeAccountId: { self.activeAccountId }
        )
        guard generation == tapGeneration, activeAccountId != nil else { return }
        route = result
    }
}
