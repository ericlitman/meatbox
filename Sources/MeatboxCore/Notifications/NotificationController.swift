import Foundation
import Observation

@MainActor @Observable
open class NotificationController: NSObject {
    public internal(set) var state = NotificationState()
    public internal(set) var route: NotificationRoute?
    let transport: any PushInboxTransport
    private let transportFor: @MainActor (AccountId) -> (any PushInboxTransport)?
    let center: any NotificationCenterClient
    private let deviceId: DeviceId
    private let environment: PushEnvironment
    let preferences: UserDefaults
    let preferenceKey: String
    private let removals: PushRemovalRegistry
    private(set) var activeAccountId: AccountId?
    private var token: Data?
    var policy = NotificationPolicyEngine()
    var cache = InboxCache()
    private var writes: Task<Void, Never>?
    private var registrationGeneration = 0
    private var checkingPermission = false
    private var promptPending = false
    private var reconnecting = false
    private var cleanedUp = false
    private var removal: Task<Bool, Never>?
    private var reconnectRequested = false
    var tapGeneration = 0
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
        choose(enabled)
        preferences.set(enabled, forKey: preferenceKey)
        preferences.set(enabled && !foreground, forKey: preferenceKey + ".pending")
        if !enabled {
            removals.insert(transport.accountId)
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
        choose(enabled)
        preferences.removeObject(forKey: preferenceKey + ".pending")
        preferences.set(enabled, forKey: preferenceKey)
        if enabled {
            await requestRegistration(prompt: true)
        } else {
            await removeRegistration()
        }
    }

    private func choose(_ enabled: Bool) {
        if enabled != state.enabled {
            registrationGeneration += 1
        }
        if !enabled {
            state.registration = .disabled
        }
        state.enabled = enabled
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
            resumeReconnect()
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
        } else {
            token = nil
            state.registration = .disabled
            await requestRegistration(prompt: true)
        }
    }

    public func didRegister(_ token: Data) async {
        guard self.token != token || state.registration != .registered else { return }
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
        guard activeAccountId != nil, state.enabled, state.registration == .registering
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
        registrationGeneration += 1
        state.enabled = false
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
