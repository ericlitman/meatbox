import Foundation

public extension NotificationController {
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
            await center.setBadge(count)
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
              let store, store.freshness == .live else { return false }
        await reconcile(store.cache, freshness: store.freshness)
        guard activeAccountId == account, self.store === store, store.freshness == .live,
              store.cache.coveredRequest(for: event, accountId: account) != nil,
              let alert = policy.alert(for: event, activeAccountId: account,
                                       cache: store.cache, state: state) else { return false }
        if alert.title == title, alert.body == body {
            return true
        }
        await center.present(alert)
        return false
    }

    func tapped(_ event: NotificationEvent) async {
        tapGeneration += 1
        let generation = tapGeneration
        guard let account = activeAccountId else { return }
        guard event.accountId == account, transport.accountId == account else {
            route = .unavailable(.wrongAccount)
            return
        }
        policy.observe(event)
        state.clientObservedAt = now()
        guard let store else {
            route = .unavailable(.refreshFailed)
            return
        }
        let cached = NotificationRouteResolver.resolve(
            event, in: store.cache, activeAccountId: account, now: now()
        )
        switch cached {
        case .review, .receipt:
            route = cached
            Task { [weak self] in _ = await self?.refreshInbox(nil) }
        case .unavailable:
            let refreshed = await refreshInbox(event)
            guard generation == tapGeneration, activeAccountId == account,
                  self.store === store else { return }
            route = refreshed ? NotificationRouteResolver.resolve(
                event, in: store.cache, activeAccountId: account, now: now()
            ) : .unavailable(.refreshFailed)
        }
    }

    private func refreshInbox(_ event: NotificationEvent?) async -> Bool {
        guard let store, activeAccountId != nil else { return false }
        if let refreshStore {
            return await refreshStore(event)
        }
        do {
            try await store.refresh(for: event)
            return self.store === store
        } catch { return false }
    }
}
