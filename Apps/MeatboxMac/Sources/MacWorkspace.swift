import AppKit
import MeatboxCore
import Observation

// swiftlint:disable file_length

typealias SavedAccount = ServerAccount

@MainActor @Observable
final class MacWorkspace {
    static let hostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    static let deviceLabel = "\(hostName) (Meatbox for Mac)"
    let root = URL.applicationSupportDirectory.appending(path: "Meatbox")
    @ObservationIgnored private lazy var credentials = KeychainCredentialStore(root: root)
    @ObservationIgnored private lazy var sessions = AccountSessionManager(root: root,
                                                                          credentials: credentials)
    weak var coordinator: MacAppCoordinator?
    let helper: MacServiceHelperController
    var updater: MacUpdaterController?
    @ObservationIgnored lazy var setup = SetupSession(workspace: self)
    @ObservationIgnored private(set) var bootstrap: Task<Void, Error>?
    let t3Integration = MacT3Integration()
    let approval = PairingApproval()
    @ObservationIgnored lazy var enrollment = OwnerEnrollment(root: root)
    var discoveredServers: [ServerCandidate] = []
    @ObservationIgnored var bonjour: [URL] = []
    let shortcut = GlobalShortcutController()
    private(set) var accounts: [SavedAccount] = []
    var current: SavedAccount?
    private(set) var store: InboxStore?
    private(set) var media: AttachmentStore?
    private(set) var notifications: MacNotificationController?
    @ObservationIgnored var alerts: AppleNotificationCenter?
    @ObservationIgnored let cloudAlerts = CloudKitAlerts()
    @ObservationIgnored let cloudInbox = CloudInbox()
    @ObservationIgnored var cloudSync: Task<Bool, Never>?
    @ObservationIgnored var cloudBridge: Task<Void, Never>?
    @ObservationIgnored var cloudStorageIsFull = false
    @ObservationIgnored var hostUpdateLoop: Task<Void, Never>?
    @ObservationIgnored var liveSync: LiveSyncSession?
    @ObservationIgnored private var pushTransports: [AccountId: HTTPInboxTransport] = [:]
    private(set) var health: MeatboxRuntime.LocalHealth?
    private var healthChecks = 0
    let preview: Bool
    private(set) var unsupported: [UnsupportedEnvelope] = []
    private(set) var switching = false
    private(set) var manualRefreshes = 0
    var message: String?
    var pairingLink = ""
    var pairingDraft = PairingDraft()
    private(set) var reviews: [RequestId: MacReview] = [:]
    private var requested: SavedAccount?
    private(set) var joining = false
    var confirmation: String?

    init() {
        preview = SetupFixtures.enabled || CommandLine.arguments.contains("--demo-fixtures")
        helper = MacServiceHelperController(preview: preview)
    }

    var transport: HTTPInboxTransport? {
        sessions.transport
    }

    var serverName: String {
        current?.endpoint.serverHost ?? "the server"
    }

    var connection: String {
        guard let store else { return health == nil ? "Unavailable" : "Connected" }
        switch store.freshness {
        case .unavailable, .stale: return store.syncLabel
        case .live: return "Connected"
        }
    }

    var count: ActionableCountDisplay {
        store?.projection.globalActionableCount ?? .unknownUnavailable
    }

    func savePending(_ id: RequestId) -> Bool {
        reviews[id]?.studySession?.savePending() ?? true
    }

    // swiftlint:disable:next function_body_length
    func start() async {
        do {
            if preview {
                let path = CommandLine.arguments.drop { $0 != "--demo-fixtures" }.dropFirst()
                    .first ?? ""
                let source = try PreviewInbox(file: URL(fileURLWithPath: path))
                unsupported = source.unsupported
                if let id = source.accountId {
                    let folder = URL.temporaryDirectory.appending(component: UUID().uuidString)
                    let directory = AccountDirectory(root: folder, accountId: id)
                    media = AttachmentStore(fixturesAt: URL(fileURLWithPath: path),
                                            account: directory)
                    let engine = try SyncEngine(account: directory, transport: source)
                    store = InboxStore(engine: engine, persistSummaries: false)
                }
            } else {
                if let data = UserDefaults.standard.data(forKey: "accounts") {
                    accounts = try JSONDecoder().decode([SavedAccount].self, from: data)
                }
                let defaults = UserDefaults.standard
                let stopped = defaults.bool(forKey: "localServiceStopped")
                let managed = defaults.string(forKey: "managedAccount")
                let firstIsManaged = managed != nil && accounts.first?.id.stringValue == managed
                let retainedLocalData = accounts.isEmpty
                    && MacServiceHelperController.hasServerData
                let currentBuild = MacServiceHelperController.currentBuild
                let registeredBuild = defaults.string(forKey: "localServiceBuild")
                if !stopped {
                    let agentInfo = await helper.inspectAgent()
                    let agentRunning = helper.isAgentRunning(agentInfo)
                    if firstIsManaged || helper.agentStatus == .enabled || agentRunning {
                        await checkLocalHealth()
                        let loopbackOccupied = await MacServiceHelperController
                            .isLoopbackPort7420Occupied()
                        let portOccupied = health != nil || loopbackOccupied
                        if portOccupied, !agentRunning {
                            helper.markExternal()
                        }
                        let needsLocalSetup = accounts.isEmpty
                            && !MacServiceHelperController.hasServerData
                        let action = MacServiceHelperRegistration.launchAction(
                            status: helper.agentStatus, agentRunning: agentRunning,
                            stoppedByUser: stopped, portOccupied: portOccupied,
                            managesFirstAccount: firstIsManaged,
                            needsLocalSetup: needsLocalSetup,
                            registeredBuild: registeredBuild, currentBuild: currentBuild,
                            agentBuild: agentInfo?.parentBundleVersion
                        )
                        let syncBuild = action == .none && helper.agentStatus == .enabled
                            && agentRunning && registeredBuild?.isEmpty != false
                            && !needsLocalSetup && currentBuild?.isEmpty == false
                            && agentInfo?.parentBundleVersion == currentBuild
                        if syncBuild {
                            defaults.set(currentBuild, forKey: "localServiceBuild")
                        }
                        await helper.perform(action)
                    }
                }
                await refreshLocalCLI()
                if let first = accounts.first {
                    try await activate(first)
                } else {
                    try await startWithoutSavedAccount(retainedLocalData: retainedLocalData)
                }
            }
        } catch {
            if message == nil {
                message = (error as? PairingProblem)?.message ?? error.localizedDescription
            }
        }
    }

    private func startWithoutSavedAccount(retainedLocalData: Bool) async throws {
        startCloudBridge()
        if !retainedLocalData {
            coordinator?.panel.visit(.setup)
        }
        let discovery = Task { try await discover(recoveringLocalData: retainedLocalData) }
        bootstrap = discovery
        defer { bootstrap = nil }
        do {
            try await discovery.value
        } catch {
            if !(error is CancellationError), retainedLocalData, !userIntervened {
                coordinator?.panel.visit(.setup)
            }
            throw error
        }
    }

    func refreshManually() async {
        manualRefreshes += 1
        await refresh()
    }

    @discardableResult func refresh(for event: NotificationEvent? = nil) async -> Bool {
        guard !switching else { return false }
        var refreshed = false
        if let store {
            do {
                try await store.refresh(for: event)
                refreshed = true
                if let current, let transport {
                    updateCloud(from: store, for: current, over: transport)
                }
            } catch {
                if self.store === store, store.failure == nil {
                    report(error)
                }
            }
            guard self.store === store else { return false }
            if refreshed, setup.verified != current {
                Task { await verifyOwner() }
            }
            await reconcileEndpoint()
            guard self.store === store else { return false }
            do { try reloadReviews() } catch { report(error) }
            await notifications?.reconcile(store.cache, freshness: store.freshness)
            guard self.store === store else { return false }
        } else {
            await checkLocalHealth()
        }
        monitorApprovals()
        coordinator?.updateAttention()
        return refreshed
    }

    func reloadReviews() throws {
        let requests = store?.cache.requests ?? [:]
        reviews = reviews.filter { requests[$0.key] != nil }
        var firstError: Error?
        for review in reviews.values {
            do { try review.reload() } catch { firstError = firstError ?? error }
        }
        if let firstError {
            throw firstError
        }
    }

    func activeEditor(for request: DecisionRequest, surface: MacSurface) -> MacEditor? {
        guard let review = reviews[request.identity.requestId], let store,
              review.matches(request, in: store) else { return nil }
        return MacEditor(review: review, surface: surface)
    }

    func review(_ request: DecisionRequest, in store: InboxStore) throws -> MacReview {
        guard self.store === store else { throw CancellationError() }
        let id = request.identity.requestId
        if let review = reviews[id], review.matches(request, in: store) {
            return review
        }
        let account = current.map { AccountDirectory(root: root, accountId: $0.id) }
        let review = try MacReview(request: request, store: store, directory: account?.directory)
        reviews[id] = review
        return review
    }
}

extension MacWorkspace {
    func verify(_ offer: PairingOffer) throws {
        let known = accounts.first { $0.id == offer.accountId }
        if let known, known.key != offer.publicKeyEd25519 {
            throw PairingProblem.changed
        }
    }

    func join(
        _ invitation: PairingInvitation, offer: PairingOffer, device: String,
        setupOwned: Bool = false
    ) async throws {
        guard !preview, !joining, !switching, setup.step != .installing else {
            throw CancellationError()
        }
        joining = true
        do {
            try await exchange(invitation, offer: offer, device: device,
                               setupOwned: setupOwned)
            joining = false
        } catch {
            joining = false
            coordinator?.openQueuedLinks()
            throw error
        }
    }

    private func exchange(
        _ invitation: PairingInvitation, offer: PairingOffer, device: String,
        setupOwned: Bool
    ) async throws {
        try verify(offer)
        let pair = try await invitation.exchange(offer, device: device, saved: sessions.transport)
        try Task.checkCancellation()
        let saved = SavedAccount(id: pair.accountId, name: pair.accountDisplayName,
                                 endpoint: invitation.endpoint, key: pair.publicKeyEd25519)
        do {
            try await enrollment.authorize(saved, credentialId: pair.credentialId,
                                           token: pair.token)
            await pushTransports.removeValue(forKey: saved.id)?.stop()
            try save([saved] + accounts.filter { $0.id != saved.id })
            try await activate(saved, setupOwned: setupOwned)
            guard current?.id == saved.id, store != nil else { throw PairingProblem.save }
        } catch {
            throw PairingProblem.save
        }
    }

    func finishPairing() {
        guard let current, store != nil else { return }
        confirmation = "Connected to \(current.name)"
        Task { await refresh() }
        if coordinator?.panel.surface.page == .pairing {
            coordinator?.openInbox()
        }
        coordinator?.openQueuedLinks()
    }

    func checkLocalHealth() async {
        guard !preview else { return }
        healthChecks += 1
        let check = healthChecks
        let status = try? await MeatboxRuntime.fetchHealth()
        guard check == healthChecks else { return }
        health = status
    }

    func setLocalHealth(_ status: MeatboxRuntime.LocalHealth?) {
        healthChecks += 1
        health = status
    }

    func activate(_ account: SavedAccount, setupOwned: Bool = false) async throws {
        guard !preview else { throw InboxError.invalidAction("Preview cannot switch accounts.") }
        requested = account
        guard !switching else { return }
        switching = true
        defer {
            switching = false
            if !joining {
                coordinator?.openQueuedLinks()
            }
        }
        while let next = requested {
            requested = nil
            do {
                stopLiveSync()
                await notifications?.leaveAccount()
                try reset(setupOwned: setupOwned && next == account)
                try await sessions.activate(next.id, endpoint: next.endpoint, key: next.key)
                try commit(next)
            } catch {
                guard requested != nil else { throw error }
            }
        }
    }

    private func commit(_ account: SavedAccount) throws {
        try save([account] + accounts.filter { $0.id != account.id })
        enrollment.finish(account.id)
        current = account
        Task {
            await verifyOwner()
            guard current == account else { return }
            await updateT3(.refresh)
        }
        store = sessions.inbox
        media = sessions.inbox?.attachments
        if let transport = sessions.transport, let alerts {
            notifications = try MacNotificationController(
                client: alerts, transport: transport, deviceId: .installed(),
                workspace: self, transportFor: { [weak self] in self?.pushTransport(for: $0) }
            )
        }
        monitorApprovals()
        Task { [notifications] in await notifications?.reconnect() }
        startLiveSync()
    }

    private func pushTransport(for id: AccountId) -> HTTPInboxTransport? {
        if let cached = pushTransports[id] {
            return cached
        }
        guard let saved = accounts.first(where: { $0.id == id }),
              let transport = try? HTTPInboxTransport(
                  endpoint: saved.endpoint, account: AccountDirectory(root: root, accountId: id),
                  publicKeyEd25519: saved.key, credentials: credentials
              ) else { return nil }
        pushTransports[id] = transport
        return transport
    }

    func switchAccount(_ id: AccountId) async {
        guard !joining, setup.step != .installing,
              let account = accounts.first(where: { $0.id == id }),
              coordinator?.panel.surface.save() != false else { return }
        do { try await activate(account) } catch { return accountFailed(error) }
        await refresh()
    }

    func revoke(_ id: AccountId) async {
        do { try await revokeCurrent(id) } catch { accountFailed(error) }
    }

    private func accountFailed(_ error: any Error) {
        message = error.localizedDescription
        coordinator?.settings()
    }

    private func revokeCurrent(_ id: AccountId) async throws {
        guard let current, current.id == id, !switching, !joining,
              setup.step != .installing else { return }
        await updateT3(.uninstall)
        stopLiveSync()
        await notifications?.disconnect()
        try reset()
        await pushTransports.removeValue(forKey: current.id)?.stop()
        try sessions.revoke(current.id)
        SyncedEnrollmentStore.dismiss(current.id)
        RemoteServerHosts[current.id] = nil
        try save(accounts.filter { $0.id != current.id })
        updateCloud { [cloudAlerts] in try await cloudAlerts?.deleteAlerts(for: current.id) }
        if let next = accounts.first {
            try await activate(next)
        }
        await refresh()
    }

    func save(_ list: [SavedAccount]) throws {
        let data = try JSONEncoder().encode(list)
        recordOwedCloudInboxes(removing: accounts.map(\.id), keeping: list.map(\.id))
        UserDefaults.standard.set(data, forKey: "accounts")
        accounts = list
    }

    private func reset(setupOwned: Bool = false) throws {
        t3Integration.cancel()
        startCloudBridge()
        if !setupOwned {
            setup.reset()
        }
        setup.verified = nil
        setup.showingCode = false
        approval.stop()
        try sessions.close()
        if !joining, !setupOwned || coordinator?.panel.surface.selection != nil {
            coordinator?.resetSurfaces()
        }
        confirmation = nil
        pairingDraft = PairingDraft()
        reviews.removeAll()
        current = nil
        media = nil
        notifications = nil
        store = nil
        healthChecks += 1
        health = nil
        message = nil
        coordinator?.updateAttention()
    }
}

extension MacWorkspace {
    func requestApproval(
        _ account: ServerAccount, setupOwned: Bool = false,
        display: @escaping @MainActor @Sendable (String) -> Void
    ) async throws {
        guard !joining, !switching, !preview, !accounts.contains(where: { $0.id == account.id }),
              account.matches(discoveredServers) else { throw PairingProblem.changed }
        joining = true
        defer {
            joining = false
            coordinator?.openQueuedLinks()
        }
        try await enrollment.requestApproval(account, device: Self.deviceLabel, display: display)
        try Task.checkCancellation()
        guard account.matches(discoveredServers) else { throw PairingProblem.changed }
        try await activate(account, setupOwned: setupOwned)
        if !setupOwned {
            coordinator?.openInbox()
        }
        Task { await refresh() }
    }
}
