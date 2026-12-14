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
    private let center: any NotificationCenterClient
    private let deviceId: DeviceId
    private let platform: PushPlatform
    private let environment: PushEnvironment
    private let preferences: UserDefaults
    private let preferenceKey: String
    private var activeAccountId: AccountId?
    private var token: Data?
    private var policy = NotificationPolicyEngine()
    private var cache = InboxCache()
    private var writes: Task<Void, Never>?
    private var registrationGeneration = 0
    private var tapGeneration = 0
    private var removalKey: String {
        preferenceKey + ".removing"
    }

    public init(
        transport: any PushInboxTransport, center: any NotificationCenterClient,
        deviceId: DeviceId, platform: PushPlatform, environment: PushEnvironment,
        preferences: UserDefaults = .standard
    ) {
        self.transport = transport
        self.center = center
        self.deviceId = deviceId
        self.platform = platform
        self.environment = environment
        self.preferences = preferences
        activeAccountId = transport.accountId
        let account = transport.accountId?.stringValue ?? ""
        preferenceKey = "notifications.\(account).\(deviceId.stringValue)"
        super.init()
        state.enabled = preferences.bool(forKey: preferenceKey)
        state.previewMode = preferences.string(forKey: preferenceKey + ".preview")
            .flatMap(NotificationPreview.init(rawValue:)) ?? .generic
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
            await didRegister(token)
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
        guard state.enabled, activeAccountId != nil, !token.isEmpty,
              state.permission == .authorized || state.permission == .provisional
        else { return }
        self.token = token
        let registration = PushRegistration(deviceId: deviceId, platform: platform,
                                            environment: environment, token: token,
                                            previewMode: state.previewMode)
        let generation = registrationGeneration
        await serialize {
            guard generation == self.registrationGeneration else { return }
            do {
                try await self.transport.registerPush(registration)
                guard generation == self.registrationGeneration else { return }
                self.preferences.removeObject(forKey: self.removalKey)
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

    public func setActiveReview(_ requestId: RequestId?) async {
        state.review = requestId.map { ActiveReview(requestId: $0,
                                                    expiresAt: Date().addingTimeInterval(120)) }
        await serialize {
            try? await self.transport.setActiveReview(requestId, ttlSeconds: 120)
        }
    }

    public func readerDismissed() async {
        await setActiveReview(nil)
    }

    public func disconnect() async {
        preferences.set(true, forKey: removalKey)
        preferences.set(false, forKey: preferenceKey)
        activeAccountId = nil
        state.enabled = false
        route = nil
        await removeRegistration()
    }

    private func removeRegistration() async {
        registrationGeneration += 1
        token = nil
        state.review = nil
        state.registration = .removalPending
        preferences.set(true, forKey: removalKey)
        await serialize {
            try? await self.transport.setActiveReview(nil, ttlSeconds: 120)
            do {
                try await self.transport.deletePush()
                self.preferences.removeObject(forKey: self.removalKey)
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
        if preferences.bool(forKey: removalKey) {
            await removeRegistration()
        }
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
        guard let account = activeAccountId, let event = NotificationEvent(change: change),
              (current.cursor ?? 0) >= (cache.cursor ?? 0),
              let alert = policy.alert(for: event, activeAccountId: account,
                                       cache: current, state: state) else { return }
        cache = current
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
