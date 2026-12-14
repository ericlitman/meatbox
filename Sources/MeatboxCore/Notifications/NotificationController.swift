import Foundation
import Observation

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

@MainActor @Observable
open class NotificationController: NSObject {
    public private(set) var state = NotificationState()
    public private(set) var route: NotificationRoute?
    private let transport: any PushInboxTransport
    private let transportFor: @MainActor (AccountId) -> (any PushInboxTransport)?
    private let center: any NotificationCenterClient
    private let deviceId: DeviceId
    private let platform: PushPlatform
    private let environment: PushEnvironment
    private let preferences: UserDefaults
    private let preferenceKey: String
    private let removals: PushRemovalRegistry
    private var activeAccountId: AccountId?
    private var token: Data?
    private var policy = NotificationPolicyEngine()
    private var cache = InboxCache()
    private var writes: Task<Void, Never>?
    private var registrationGeneration = 0
    private var tapGeneration = 0
    private let leaseRenewal: Duration
    private var reviews: [SurfaceReview] = []
    private var reviewSuspended = false
    private var renewal: Task<Void, Never>?

    public init(
        transport: any PushInboxTransport, center: any NotificationCenterClient,
        deviceId: DeviceId, platform: PushPlatform, environment: PushEnvironment,
        preferences: UserDefaults = .standard,
        transportFor: @escaping @MainActor (AccountId) -> (any PushInboxTransport)? = { _ in nil },
        leaseRenewal: Duration = .seconds(60)
    ) {
        self.transport = transport
        self.transportFor = transportFor
        self.center = center
        self.deviceId = deviceId
        self.platform = platform
        self.environment = environment
        self.preferences = preferences
        self.leaseRenewal = leaseRenewal
        removals = PushRemovalRegistry(preferences: preferences, deviceId: deviceId)
        activeAccountId = transport.accountId
        let account = transport.accountId?.stringValue ?? ""
        preferenceKey = "notifications.\(account).\(deviceId.stringValue)"
        super.init()
        state.enabled = preferences.bool(forKey: preferenceKey)
        state.previewMode = preferences.string(forKey: preferenceKey + ".preview")
            .flatMap(NotificationPreview.init(rawValue:)) ?? .generic
        state.quietArtifactsMuted = preferences.object(forKey: preferenceKey + ".quietArtifacts")
            as? Bool ?? true
        center.attach(self)
    }

    public func setEnabled(_ enabled: Bool) async {
        guard activeAccountId != nil else { return }
        state.enabled = enabled
        preferences.set(enabled, forKey: preferenceKey)
        if enabled {
            await requestRegistration(prompt: true)
        } else {
            await removeRegistration()
        }
    }

    public func setPreview(_ mode: NotificationPreview) async {
        state.previewMode = mode
        preferences.set(mode.rawValue, forKey: preferenceKey + ".preview")
        if let token {
            await register(token, refreshed: false)
        }
    }

    public func setQuietArtifactsMuted(_ muted: Bool) async {
        state.quietArtifactsMuted = muted
        preferences.set(muted, forKey: preferenceKey + ".quietArtifacts")
        if let token {
            await register(token, refreshed: false)
        }
    }

    private func requestRegistration(prompt: Bool) async {
        state.permission = await center.permission(request: prompt)
        guard state.enabled, activeAccountId != nil else { return }
        guard state.permission == .authorized || state.permission == .provisional else {
            await removeRegistration()
            return
        }
        state.registration = .registering
        center.register()
    }

    public func didRegister(_ token: Data) async {
        await register(token, refreshed: true)
    }

    private func register(_ token: Data, refreshed: Bool) async {
        guard state.enabled, activeAccountId != nil, !token.isEmpty,
              state.permission == .authorized || state.permission == .provisional
        else { return }
        self.token = token
        let registration = PushRegistration(deviceId: deviceId, platform: platform,
                                            environment: environment, token: token,
                                            previewMode: state.previewMode,
                                            quietArtifactsMuted: state.quietArtifactsMuted,
                                            tokenRefreshed: refreshed)
        let generation = registrationGeneration
        await serialize {
            guard generation == self.registrationGeneration else { return }
            do {
                try await self.transport.registerPush(registration)
                guard generation == self.registrationGeneration else { return }
                self.removals.remove(self.transport.accountId)
                self.state.registration = .registered
            } catch {
                guard generation == self.registrationGeneration else { return }
                self.state.registration = .unavailable
            }
        }
        state.capability = try? await transport.notificationStatus()
    }

    public func registrationFailed(_ error: any Error) {
        let failure = error as NSError
        state.registration = failure.domain == NSCocoaErrorDomain && failure.code == 3000
            ? .missingEntitlement : .unavailable
    }

    private func serialize(_ operation: @escaping @MainActor () async -> Void) async {
        let previous = writes
        let task = Task {
            await previous?.value
            await operation()
        }
        writes = task
        await task.value
    }

    public func consumeRoute() -> NotificationRoute? {
        defer { route = nil }
        return route
    }

    public func disconnect() async {
        preferences.set(false, forKey: preferenceKey)
        activeAccountId = nil
        state.enabled = false
        route = nil
        reviews = []
        renewal?.cancel()
        await removeRegistration()
    }

    private func removeRegistration() async {
        registrationGeneration += 1
        token = nil
        state.review = nil
        state.registration = .removalPending
        removals.insert(transport.accountId)
        await serialize {
            try? await self.transport.setActiveReview(nil, ttlSeconds: 120)
            do {
                try await self.transport.deletePush()
                self.removals.remove(self.transport.accountId)
                self.state.registration = .disabled
                self.state.capability = nil
            } catch {
                self.state.registration = .removalPending
            }
        }
        let delivered = await center.delivered()
        center.remove(delivered.compactMap { $1.accountId == transport.accountId ? $0 : nil })
        await center.setBadge(0)
    }

    public func reconnect() async {
        await retryRemovals()
        guard activeAccountId != nil else { return }
        if state.enabled {
            await requestRegistration(prompt: false)
        } else {
            state.permission = await center.permission(request: false)
        }
        state.capability = try? await transport.notificationStatus()
        guard let refreshed = await refreshedCache() else { return }
        await reconcile(refreshed, freshness: .live)
    }

    private func retryRemovals() async {
        if let account = transport.accountId, removals.contains(account) {
            await removeRegistration()
        }
        await serialize {
            await self.removals.retry(excluding: self.transport.accountId,
                                      transportFor: self.transportFor)
        }
    }

    private func refreshedCache() async -> InboxCache? {
        guard let account = activeAccountId, let snapshot = try? await transport.snapshot(),
              account == activeAccountId else { return nil }
        var refreshed = cache
        guard snapshot.cursor >= (cache.cursor ?? 0),
              (try? refreshed.reset(snapshot, account: account)) != nil else { return nil }
        return refreshed
    }

    public func reconcile(_ current: InboxCache, freshness: SyncFreshness) async {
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

    public func foregroundSync(_ change: SyncChange, cache current: InboxCache) async {
        guard let account = activeAccountId else { return }
        await reconcile(current, freshness: .live)
        guard account == activeAccountId, let event = NotificationEvent(change: change),
              let alert = policy.alert(for: event, activeAccountId: account,
                                       cache: cache, state: state) else { return }
        await center.present(alert)
    }

    func foregroundPush(_ event: NotificationEvent, title: String, body: String) async -> Bool {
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

    public func tapped(_ event: NotificationEvent) async {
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

private struct SurfaceReview {
    let surface: UUID
    let requestId: RequestId
}

public extension NotificationController {
    func setActiveReview(_ requestId: RequestId?, surface: UUID) async {
        reviews.removeAll { $0.surface == surface }
        if let requestId {
            reviews.append(SurfaceReview(surface: surface, requestId: requestId))
        }
        await assertReview()
    }

    func readerDismissed(surface: UUID) async {
        await setActiveReview(nil, surface: surface)
    }

    func suspendReview() async {
        reviewSuspended = true
        await assertReview()
    }

    func resumeReview() async {
        reviewSuspended = false
        await assertReview()
    }

    private func assertReview() async {
        let requestId = reviewSuspended ? nil : reviews.last?.requestId
        renewal?.cancel()
        renewal = requestId.map { renew($0) }
        await sendLease(requestId)
    }

    private func renew(_ requestId: RequestId) -> Task<Void, Never> {
        let interval = leaseRenewal
        return Task { [weak self] in
            while await (try? Task.sleep(for: interval)) != nil {
                guard let self, !Task.isCancelled else { return }
                await sendLease(requestId)
            }
        }
    }

    private func sendLease(_ requestId: RequestId?) async {
        state.review = requestId.map { ActiveReview(requestId: $0,
                                                    expiresAt: Date().addingTimeInterval(120)) }
        await serialize {
            try? await self.transport.setActiveReview(requestId, ttlSeconds: 120)
        }
    }
}
