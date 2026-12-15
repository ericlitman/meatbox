import Foundation
import Observation

@MainActor @Observable
open class NotificationController: NSObject {
    public private(set) var state = NotificationState()
    public private(set) var route: NotificationRoute?
    private let transport: any PushInboxTransport
    private let transportFor: @MainActor (AccountId) -> (any PushInboxTransport)?
    private let center: any NotificationCenterClient
    private let deviceId: DeviceId
    private let environment: PushEnvironment
    let preferences: UserDefaults
    let preferenceKey: String
    private let removals: PushRemovalRegistry
    private(set) var activeAccountId: AccountId?
    private var token: Data?
    private var policy = NotificationPolicyEngine()
    private var cache = InboxCache()
    private var writes: Task<Void, Never>?
    private var registrationGeneration = 0
    private var checkingPermission = false
    private var promptPending = false
    private var reconnecting = false
    private var cleanedUp = false
    private var removal: Task<Void, Never>?
    private var tapGeneration = 0
    let leaseRenewal: Duration
    var reviews: [SurfaceReview] = []
    var reviewSuspended = false
    var renewal: Task<Void, Never>?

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
        self.environment = environment
        self.preferences = preferences
        self.leaseRenewal = leaseRenewal
        removals = PushRemovalRegistry(preferences: preferences, deviceId: deviceId)
        activeAccountId = transport.accountId
        preferenceKey = Self.key(account: transport.accountId, device: deviceId)
        super.init()
        state.enabled = Self.preference(account: activeAccountId, device: deviceId,
                                        defaults: preferences)
        state.platform = platform
        state.previewMode = preferences.string(forKey: preferenceKey + ".preview")
            .flatMap(NotificationPreview.init(rawValue:)) ?? .generic
        state.quietArtifactsMuted = preferences.object(forKey: preferenceKey + ".quietArtifacts")
            as? Bool ?? true
        center.attach(self)
    }

    public func paired(enabled: Bool, foreground: Bool) async {
        guard activeAccountId != nil else { return }
        state.enabled = enabled
        preferences.set(enabled, forKey: preferenceKey)
        preferences.set(enabled && !foreground, forKey: preferenceKey + ".pending")
        if !enabled {
            Task {
                if !state.enabled, activeAccountId != nil {
                    await removeRegistration()
                }
            }
        } else if foreground {
            await requestRegistration(prompt: true)
        }
    }

    public func setEnabled(_ enabled: Bool) async {
        guard activeAccountId != nil else { return }
        state.enabled = enabled
        preferences.removeObject(forKey: preferenceKey + ".pending")
        preferences.set(enabled, forKey: preferenceKey)
        if enabled {
            await requestRegistration(prompt: true)
        } else {
            await removeRegistration()
        }
    }

    public func setPreview(_ mode: NotificationPreview) async {
        guard activeAccountId != nil else { return }
        state.previewMode = mode
        preferences.set(mode.rawValue, forKey: preferenceKey + ".preview")
        if let token {
            await register(token, refreshed: false)
        }
    }

    public func setQuietArtifactsMuted(_ muted: Bool) async {
        guard activeAccountId != nil else { return }
        state.quietArtifactsMuted = muted
        preferences.set(muted, forKey: preferenceKey + ".quietArtifacts")
        if let token {
            await register(token, refreshed: false)
        }
    }

    private func requestRegistration(prompt: Bool) async {
        guard activeAccountId != nil, state.enabled else { return }
        if checkingPermission {
            promptPending = promptPending || prompt
            return
        }
        checkingPermission = true
        defer {
            checkingPermission = false
            if promptPending {
                promptPending = false
                Task { await requestRegistration(prompt: true) }
            }
        }
        let generation = registrationGeneration
        var permission = await center.permission(request: false)
        guard generation == registrationGeneration else { return }
        if prompt, permission == .undetermined {
            permission = await center.permission(request: true)
            guard generation == registrationGeneration else { return }
        }
        state.permission = permission
        if permission == .denied {
            if !cleanedUp, prompt {
                Task { await removeRegistration() }
            } else if !cleanedUp {
                await removeRegistration()
            }
            return
        }
        guard permission == .authorized || permission == .provisional,
              state.registration != .registering, state.registration != .registered else { return }
        cleanedUp = false
        state.registration = .registering
        center.register()
    }

    public func retry() async {
        guard activeAccountId != nil else { return }
        if !state.enabled || state.permission == .denied {
            await removeRegistration()
        } else if let token {
            await register(token, refreshed: false)
        } else {
            await requestRegistration(prompt: true)
        }
    }

    public func didRegister(_ token: Data) async {
        guard self.token != token else { return }
        await register(token, refreshed: true)
    }

    private func register(_ token: Data, refreshed: Bool) async {
        guard state.enabled, activeAccountId != nil, !token.isEmpty,
              state.permission == .authorized || state.permission == .provisional
        else { return }
        self.token = token
        state.registration = .registering
        let registration = PushRegistration(deviceId: deviceId, platform: state.platform,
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
                let status = try? await self.transport.notificationStatus()
                guard generation == self.registrationGeneration else { return }
                self.state.capability = status
                self.state.registration = .registered
            } catch {
                guard generation == self.registrationGeneration else { return }
                self.state.registration = .unavailable
            }
        }
    }

    public func registrationFailed(_ error: any Error) {
        guard activeAccountId != nil, state.enabled, state.registration == .registering,
              token == nil else { return }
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
}

public extension NotificationController {
    func leaveAccount() async {
        guard let account = activeAccountId else { return }
        let reviewing = state.review != nil
        deactivate()
        if reviewing {
            await serialize { try? await self.transport.setActiveReview(nil, ttlSeconds: 120) }
        }
        let events = await center.delivered()
        center.remove(events.compactMap { $1.accountId == account ? $0 : nil })
        await center.setBadge(0)
    }

    func deactivate() {
        activeAccountId = nil
        registrationGeneration += 1
        state.enabled = false
        state.review = nil
        route = nil
        reviews = []
        renewal?.cancel()
        token = nil
    }

    func disconnect() async {
        if let removal {
            await removal.value
        }
        deactivate()
        await removeRegistration()
    }

    private func removeRegistration() async {
        if let removal {
            await removal.value
            return
        }
        let task = Task { await performRemoval() }
        removal = task
        await task.value
        removal = nil
    }

    private func performRemoval() async {
        registrationGeneration += 1
        token = nil
        let generation = registrationGeneration
        state.registration = .removalPending
        removals.insert(transport.accountId)
        await serialize {
            try? await self.transport.setActiveReview(nil, ttlSeconds: 120)
            do {
                try await self.transport.deletePush()
                guard generation == self.registrationGeneration else { return }
                self.removals.remove(self.transport.accountId)
                self.cleanedUp = true
                self.state.registration = .disabled
                self.state.capability = nil
            } catch {
                guard generation == self.registrationGeneration else { return }
                self.state.registration = .removalPending
            }
        }
        let delivered = await center.delivered()
        guard generation == registrationGeneration else { return }
        center.remove(delivered.compactMap { $1.accountId == transport.accountId ? $0 : nil })
        await center.setBadge(0)
    }

    func reconnect() async {
        guard !reconnecting, !checkingPermission, removal == nil else { return }
        if activeAccountId == nil, state.registration != .removalPending {
            return
        }
        reconnecting = true
        defer { reconnecting = false }
        let pending = transport.accountId.map(removals.contains) == true
        if pending {
            await removeRegistration()
        }
        await serialize {
            await self.removals.retry(excluding: self.transport.accountId,
                                      transportFor: self.transportFor)
        }
        guard activeAccountId != nil, !needsFirstVisit,
              !preferences.bool(forKey: preferenceKey + ".pending") else { return }
        guard state.enabled else {
            if !pending, !cleanedUp {
                await removeRegistration()
            }
            return
        }
        await requestRegistration(prompt: false)
        let generation = registrationGeneration
        if state.registration == .registered {
            let status = try? await transport.notificationStatus()
            guard generation == registrationGeneration else { return }
            state.capability = status
        }
        guard let refreshed = await refreshedCache() else { return }
        await reconcile(refreshed, freshness: .live)
    }
}

public extension NotificationController {
    private func refreshedCache() async -> InboxCache? {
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

extension NotificationController {
    func sendLease(_ requestId: RequestId?) async {
        guard activeAccountId != nil else { return }
        state.review = requestId.map { ActiveReview(requestId: $0,
                                                    expiresAt: Date().addingTimeInterval(120)) }
        await serialize {
            guard self.activeAccountId != nil else { return }
            try? await self.transport.setActiveReview(requestId, ttlSeconds: 120)
        }
    }
}
