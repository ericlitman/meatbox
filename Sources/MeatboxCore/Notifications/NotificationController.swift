import Foundation
import Observation

@MainActor @Observable
open class NotificationController: NSObject {
    public internal(set) var state = NotificationState()
    public internal(set) var route: NotificationRoute?
    let store: InboxStore?
    let refreshStore: (@MainActor (NotificationEvent?) async -> Bool)?
    let now: @MainActor () -> Date
    let transport: any PushInboxTransport
    private let transportFor: @MainActor (AccountId) -> (any PushInboxTransport)?
    let center: any NotificationCenterClient
    private let deviceId: DeviceId
    private let environment: PushEnvironment
    private let preferences: UserDefaults
    private let preferenceKey: String
    private let foreground: @MainActor () -> Bool
    private let removals: PushRemovalRegistry
    private(set) var activeAccountId: AccountId?
    private var token: Data?
    var policy = NotificationPolicyEngine()
    var cache = InboxCache()
    private var writes: Task<Void, Never>?
    private var registrationGeneration = 0
    private var statusGeneration = 0
    private var checkingPermission = false
    private var reconnecting = false
    private var cleanedUp = false
    private var removal: Task<Bool, Never>?
    private var reconnectRequested = false
    let readiness: CardReadinessCoordinator
    var pendingAlerts: [RequestId: PendingAlert] = [:]
    var tapGeneration = 0
    let leaseRenewal: Duration
    var reviews: [SurfaceReview] = []
    var reviewSuspended = false
    var renewal: Task<Void, Never>?

    public init(
        transport: any PushInboxTransport, center: any NotificationCenterClient,
        deviceId: DeviceId, platform: PushPlatform, environment: PushEnvironment,
        foreground: @escaping @MainActor () -> Bool, preferences: UserDefaults = .standard,
        transportFor: @escaping @MainActor (AccountId) -> (any PushInboxTransport)? = { _ in nil },
        leaseRenewal: Duration = .seconds(60), store: InboxStore? = nil,
        refreshInbox: (@MainActor (NotificationEvent?) async -> Bool)? = nil,
        readiness: CardReadinessCoordinator = CardReadinessCoordinator(),
        now: @escaping @MainActor () -> Date = Date.init,
        cloudAlertStatus: @escaping @MainActor () -> CloudAlertAvailability = { .notConfigured }
    ) {
        self.readiness = readiness
        self.store = store
        refreshStore = refreshInbox
        self.now = now
        self.cloudAlertStatus = cloudAlertStatus
        self.transport = transport
        self.transportFor = transportFor
        self.center = center
        self.deviceId = deviceId
        self.environment = environment
        self.foreground = foreground
        self.preferences = preferences
        self.leaseRenewal = leaseRenewal
        removals = PushRemovalRegistry(preferences: preferences, deviceId: deviceId)
        activeAccountId = transport.accountId
        preferenceKey = Self.key(account: transport.accountId, device: deviceId)
        super.init()
        state.platform = platform
        state.quietArtifactsMuted = preferences.object(forKey: preferenceKey + ".quietArtifacts")
            as? Bool ?? true
        state.soundsEnabled = preferences.object(forKey: preferenceKey + ".soundsEnabled")
            as? Bool ?? true
        center.attach(self)
    }

    private let cloudAlertStatus: @MainActor () -> CloudAlertAvailability

    @discardableResult
    public func setSoundsEnabled(_ enabled: Bool) -> Task<Void, Never> {
        guard activeAccountId != nil, state.soundsEnabled != enabled else { return Task {} }
        state.soundsEnabled = enabled
        preferences.set(enabled, forKey: preferenceKey + ".soundsEnabled")
        guard let token else { return Task {} }
        return Task { await self.register(token, refreshed: false) }
    }

    public func setQuietArtifactsMuted(_ muted: Bool) async {
        guard activeAccountId != nil else { return }
        state.quietArtifactsMuted = muted
        preferences.set(muted, forKey: preferenceKey + ".quietArtifacts")
        if let token {
            await register(token, refreshed: false)
        }
    }

    private func registrationPermission() async -> NotificationPermission {
        let generation = registrationGeneration
        let permission = await center.permission(request: false)
        guard generation == registrationGeneration, foreground() else { return permission }
        let key = "notifications.soundAuthorized.\(deviceId.stringValue)"
        if permission == .undetermined {
            let granted = await center.permission(request: true)
            if generation == registrationGeneration, granted == .authorized {
                preferences.set(true, forKey: key)
            }
            return granted
        }
        guard permission == .authorized, !preferences.bool(forKey: key) else { return permission }
        let upgraded = await center.upgradeSoundAuthorization()
        guard generation == registrationGeneration else { return permission }
        if upgraded {
            preferences.set(true, forKey: key)
        }
        return await center.permission(request: false)
    }

    private func requestRegistration() async {
        guard activeAccountId != nil, !checkingPermission else { return }
        checkingPermission = true
        defer {
            checkingPermission = false
            resumeReconnect()
        }
        let generation = registrationGeneration
        let permission = await registrationPermission()
        guard generation == registrationGeneration else { return }
        state.permission = permission
        if permission == .denied {
            if !cleanedUp {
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
        if state.permission == .denied {
            await removeRegistration()
        } else {
            token = nil
            state.registration = .disabled
            await requestRegistration()
        }
    }

    public func didRegister(_ token: Data) async {
        guard self.token != token || state.registration != .registered else { return }
        await register(token, refreshed: true)
    }

    private func register(_ token: Data, refreshed: Bool) async {
        guard activeAccountId != nil, !token.isEmpty,
              state.permission == .authorized || state.permission == .provisional
        else { return }
        self.token = token
        state.registration = .registering
        let registration = PushRegistration(deviceId: deviceId, platform: state.platform,
                                            environment: environment, token: token,
                                            quietArtifactsMuted: state.quietArtifactsMuted,
                                            soundsEnabled: state.soundsEnabled,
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
                self.statusGeneration += 1
                self.state.capability = status
                self.state.registration = .registered
            } catch {
                guard generation == self.registrationGeneration else { return }
                self.state.registration = .unavailable
            }
        }
    }

    public func registrationFailed(_ error: any Error) {
        guard activeAccountId != nil, state.registration == .registering
        else { return }
        let failure = error as NSError
        state.registration = failure.domain == NSCocoaErrorDomain && failure.code == 3000
            ? .missingEntitlement : .unavailable
    }

    func serialize(_ operation: @escaping @MainActor () async -> Void) async {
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
        await writes?.value
        let events = await center.delivered()
        center.remove(events.compactMap { $1.accountId == account ? $0 : nil })
        await center.setBadge(0)
    }

    func deactivate() {
        activeAccountId = nil
        for pending in pendingAlerts.values {
            pending.task?.cancel()
        }
        pendingAlerts.removeAll()
        registrationGeneration += 1
        statusGeneration += 1
        state.review = nil
        route = nil
        reviews = []
        renewal?.cancel()
        token = nil
    }

    func disconnect() async {
        _ = await removal?.value
        deactivate()
        await removeRegistration()
    }

    private func removeRegistration() async {
        let generation = registrationGeneration
        if let removal {
            guard await !removal.value, generation == registrationGeneration else { return }
        }
        let task = Task { await performRemoval(expected: generation) }
        removal = task
        _ = await task.value
        guard removal == task else { return }
        removal = nil
        resumeReconnect()
    }

    private func performRemoval(expected: Int) async -> Bool {
        guard expected == registrationGeneration else { return false }
        registrationGeneration += 1
        statusGeneration += 1
        token = nil
        let generation = registrationGeneration
        state.registration = .removalPending
        removals.insert(transport.accountId)
        await serialize {
            try? await self.transport.setActiveReview(nil, ttlSeconds: 120)
            do {
                try await self.transport.deletePush(deviceId: self.deviceId)
                self.removals.remove(self.transport.accountId)
                guard generation == self.registrationGeneration else { return }
                self.cleanedUp = true
                self.state.registration = .disabled
                self.state.capability = nil
            } catch {
                guard generation == self.registrationGeneration else { return }
                self.state.registration = .removalPending
            }
        }
        let delivered = await center.delivered()
        guard generation == registrationGeneration else { return false }
        center.remove(delivered.compactMap { $1.accountId == transport.accountId ? $0 : nil })
        await center.setBadge(0)
        return generation == registrationGeneration
    }

    private func resumeReconnect() {
        guard reconnectRequested, !reconnecting, !checkingPermission, removal == nil else { return }
        Task { await reconnect() }
    }

    func reconnect() async {
        guard !reconnecting, !checkingPermission, removal == nil else {
            reconnectRequested = true
            return
        }
        reconnectRequested = false
        if activeAccountId == nil, state.registration != .removalPending {
            return
        }
        reconnecting = true
        defer {
            reconnecting = false
            resumeReconnect()
        }
        if let account = transport.accountId, removals.contains(account) {
            await removeRegistration()
        }
        await serialize {
            await self.removals.retry(excluding: self.transport.accountId,
                                      transportFor: self.transportFor)
        }
        guard activeAccountId != nil else { return }
        await requestRegistration()
        await refreshStatus()
    }

    func refreshStatus() async {
        guard activeAccountId != nil, state.registration == .registered else { return }
        let generation = registrationGeneration
        statusGeneration += 1
        let statusGen = statusGeneration
        let status = try? await transport.notificationStatus()
        guard generation == registrationGeneration, statusGen == statusGeneration,
              activeAccountId != nil, state.registration == .registered else { return }
        if let status {
            state.capability = status
        }
        state.cloudAlerts = cloudAlertStatus()
    }
}
