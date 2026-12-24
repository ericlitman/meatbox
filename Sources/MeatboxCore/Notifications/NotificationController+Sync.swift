import Foundation

extension NotificationController {
    final class PendingAlert {
        let event: NotificationEvent
        let transport: (any LiveSyncTransport)?
        let deadline: ContinuousClock.Instant?
        var task: Task<Bool, Never>?

        init(
            _ event: NotificationEvent, transport: (any LiveSyncTransport)? = nil,
            deadline: ContinuousClock.Instant? = nil
        ) {
            self.event = event
            self.transport = transport
            self.deadline = deadline
        }
    }

    func loadPermission() async {
        let permission = await center.permission(request: false)
        guard !Task.isCancelled, activeAccountId != nil else { return }
        state.permission = permission
    }

    func stopLiveAlerts() {
        for (id, pending) in pendingAlerts where pending.deadline != nil {
            pending.task?.cancel()
            pendingAlerts[id] = nil
        }
    }

    func receiveLive(
        _ publication: LivePublication, at received: ContinuousClock.Instant,
        transport: any LiveSyncTransport
    ) {
        let deadline = publication.remainingMs.map {
            received.advanced(by: .milliseconds($0) - .seconds(2))
        }
        let pending = PendingAlert(publication.event, transport: transport, deadline: deadline)
        start(pending, refresh: true)
    }
}

public extension NotificationController {
    func reconcile(_ current: InboxCache, freshness: SyncFreshness) async {
        await reconcileDelivered(current, freshness: freshness)
        guard let store, store.freshness == .live else { return }
        for pending in pendingAlerts.values where pending.task == nil {
            if store.cache.coversCursorAndVersion(of: pending.event) {
                start(pending, refresh: false)
            }
        }
    }

    private func reconcileDelivered(_ current: InboxCache, freshness: SyncFreshness) async {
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
        _ = await center.present(alert)
    }

    internal func receiveForegroundPush(
        _ event: NotificationEvent, title: String, body: String
    ) async -> Bool {
        await start(PendingAlert(event), refresh: true, remote: (title, body))?.value ?? false
    }

    internal func receiveCloudAlert(
        _ event: NotificationEvent, projectId: ProjectId?, title: String, body: String
    ) async -> Bool {
        guard accepts(event), let store else { return policy.observe(event) }
        guard store.freshness == .live, store.cache.coversCursorAndVersion(of: event) else {
            let silenced = projectId.map {
                store.cache.silences(event.requestId, in: $0, at: now())
            }
            return silenced != true && policy.observe(event)
        }
        return await foregroundPush(event, title: title, body: body)
    }

    internal func foregroundPush(
        _ event: NotificationEvent, title: String, body: String
    ) async -> Bool {
        await start(PendingAlert(event), refresh: false, remote: (title, body))?.value ?? false
    }

    @discardableResult
    private func start(
        _ pending: PendingAlert, refresh: Bool, remote: (String, String)? = nil
    ) -> Task<Bool, Never>? {
        let event = pending.event
        guard accepts(event), let store else { return nil }
        if let previous = pendingAlerts[event.requestId], previous !== pending {
            guard previous.event.eventSeq < event.eventSeq ||
                (previous.event == event && remote != nil && previous.transport != nil)
            else { return nil }
            previous.task?.cancel()
        }
        pendingAlerts[event.requestId] = pending
        pending.task = Task {
            defer { pending.task = nil }
            if refresh {
                _ = await refreshInbox(event)
            }
            guard !Task.isCancelled, store.freshness == .live,
                  store.cache.coversCursorAndVersion(of: event) else { return false }
            if current(event, in: store) {
                _ = await readiness.waitUntilReady(for: event, in: store,
                                                   activeAccountId: activeAccountId)
            }
            guard !Task.isCancelled else { return false }
            await reconcileDelivered(store.cache, freshness: store.freshness)
            return await foregroundSync(pending, in: store, remote: remote)
        }
        return pending.task
    }

    private func current(_ event: NotificationEvent, in store: InboxStore) -> Bool {
        guard let request = store.cache.coveredRequest(for: event, accountId: activeAccountId)
        else { return false }
        return request.revision.revision == event.revision &&
            request.revision.updatedAt == event.updatedAt &&
            [.open, .reference].contains(request.revision.state)
    }

    private func foregroundSync(
        _ pending: PendingAlert, in store: InboxStore, remote: (String, String)?
    ) async -> Bool {
        let event = pending.event
        guard !Task.isCancelled, let account = activeAccountId, store.freshness == .live,
              store.cache.coversCursorAndVersion(of: event) else { return false }
        let expired = pending.deadline.map { ContinuousClock.now >= $0 } ?? false
        if expired || state.permission == .denied {
            pendingAlerts[event.requestId] = nil
            return false
        }
        guard state.permission == .authorized || state.permission == .provisional,
              state.registration != .removalPending else { return false }
        var showRemote = false
        let alert = policy.alert(for: event, activeAccountId: account, cache: store.cache,
                                 state: state, now: now())
        if let alert {
            showRemote = remote?.0 == alert.title && remote?.1 == alert.body
            if !showRemote, await !center.present(alert) {
                policy.presentationFailed(event)
                return false
            }
        }
        if pendingAlerts[event.requestId] === pending {
            pendingAlerts[event.requestId] = nil
        }
        await pending.transport?.handled(eventSeqs: [event.eventSeq])
        return showRemote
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
        try? await store.reloadFromDisk()
        guard generation == tapGeneration, activeAccountId == account, self.store === store
        else { return }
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
