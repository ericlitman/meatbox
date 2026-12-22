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
            state.clientObservedAt = now()
        }
        let changes = NotificationPolicyEngine.reconciliation(
            cache: cache, freshness: freshness, accountId: account, delivered: delivered, now: now()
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
                                       cache: cache, state: state, now: now()) else { return }
        await center.present(alert)
    }

    internal func receiveForegroundPush(
        _ event: NotificationEvent, title: String, body: String
    ) async -> Bool {
        guard accepts(event), let store,
              (pendingForegroundPushes[event.requestId]?.eventSeq ?? 0) <= event.eventSeq,
              refreshingPushes.insert(event).inserted else { return false }
        pendingForegroundPushes[event.requestId] = event
        let refreshed = await refreshInbox(event)
        refreshingPushes.remove(event)
        guard refreshed, pendingForegroundPushes[event.requestId] == event,
              store.freshness == .live, store.cache.coversCursorAndVersion(of: event)
        else { return false }
        pendingForegroundPushes[event.requestId] = nil
        guard await prepare(event, in: store) else { return false }
        return await foregroundPush(event, title: title, body: body)
    }

    func retryDeferredForegroundPushes() async {
        guard let store, store.freshness == .live, let cursor = store.cache.cursor else { return }
        for (id, event) in pendingForegroundPushes where event.eventSeq <= cursor {
            guard !refreshingPushes.contains(event), pendingForegroundPushes[id] == event
            else { continue }
            pendingForegroundPushes[id] = nil
            if await prepare(event, in: store) {
                await foregroundSync(event, in: store)
            }
        }
    }

    private func current(_ event: NotificationEvent, in store: InboxStore) -> Bool {
        guard !Task.isCancelled, self.store === store, store.freshness == .live,
              let request = store.cache.coveredRequest(for: event, accountId: activeAccountId)
        else { return false }
        return request.revision.revision == event.revision &&
            request.revision.updatedAt == event.updatedAt &&
            [.open, .reference].contains(request.revision.state)
    }

    private func prepare(_ event: NotificationEvent, in store: InboxStore) async -> Bool {
        guard current(event, in: store),
              await readiness.waitUntilReady(for: event, in: store,
                                             activeAccountId: activeAccountId) != .notEligible
        else { return false }
        return current(event, in: store)
    }

    internal func prepareLiveEvents(
        _ events: [NotificationEvent], in store: InboxStore
    ) async -> [NotificationEvent] {
        var prepared: [NotificationEvent] = []
        for event in events {
            guard await prepare(event, in: store) else { break }
            prepared.append(event)
        }
        return prepared
    }

    internal func presentLiveEvents(_ events: [NotificationEvent], in store: InboxStore) async {
        for event in events {
            await foregroundSync(event, in: store)
        }
    }

    private func foregroundSync(_ event: NotificationEvent, in store: InboxStore) async {
        guard current(event, in: store), let alert = await foregroundAlert(event) else { return }
        await center.present(alert)
    }

    private func foregroundAlert(_ event: NotificationEvent) async -> NotificationAlert? {
        guard let account = activeAccountId, let store,
              current(event, in: store) else { return nil }
        await reconcile(store.cache, freshness: store.freshness)
        guard current(event, in: store) else { return nil }
        return policy.alert(for: event, activeAccountId: account, cache: store.cache,
                            state: state, now: now())
    }

    internal func foregroundPush(
        _ event: NotificationEvent, title: String, body: String
    ) async -> Bool {
        guard let alert = await foregroundAlert(event) else { return false }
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
        pendingForegroundPushes[event.requestId] = nil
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
