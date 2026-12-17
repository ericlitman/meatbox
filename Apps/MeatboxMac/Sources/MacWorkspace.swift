import AppKit
import MeatboxCore
import Observation

struct SavedAccount: Codable, Identifiable {
    let id: AccountId
    let name: String
    let endpoint: URL
    let key: String
}

@MainActor @Observable
final class MacWorkspace {
    private let root = URL.applicationSupportDirectory.appending(path: "Meatbox")
    @ObservationIgnored private lazy var credentials = KeychainCredentialStore(root: root)
    @ObservationIgnored private lazy var sessions = AccountSessionManager(root: root,
                                                                          credentials: credentials)
    weak var coordinator: MacAppCoordinator?
    let helper: MacServiceHelperController
    let summaries = InboxRowSummaries()
    let shortcut = GlobalShortcutController()
    private(set) var accounts: [SavedAccount] = []
    private(set) var current: SavedAccount?
    private(set) var store: InboxStore?
    private(set) var media: AttachmentStore?
    private(set) var notifications: MacNotificationController?
    @ObservationIgnored var alerts: AppleNotificationCenter?
    @ObservationIgnored private var pushTransports: [AccountId: HTTPInboxTransport] = [:]
    private(set) var health: MeatboxRuntime.LocalHealth?
    private var healthChecks = 0
    let preview = CommandLine.arguments.contains("--demo-fixtures")
    private(set) var unsupported: [UnsupportedEnvelope] = []
    private(set) var switching = false
    private(set) var manualRefreshes = 0
    var message: String?
    var pairingLink = ""
    private(set) var reviews: [RequestId: MacReview] = [:]
    private var requested: SavedAccount?
    private(set) var joining = false
    var confirmation: String?

    init() {
        helper = MacServiceHelperController(preview: preview)
    }

    var transport: HTTPInboxTransport? {
        sessions.transport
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
                if let first = accounts.first {
                    try await activate(first)
                }
            }
        } catch { message = error.localizedDescription }
    }

    func refreshManually() async {
        manualRefreshes += 1
        await refresh()
    }

    func refresh() async {
        guard !switching else { return }
        if let store {
            do {
                try await store.refresh()
            } catch {
                guard self.store === store else { return }
                if store.failure == nil {
                    report(error)
                }
            }
            guard self.store === store else { return }
            do { try reloadReviews() } catch { report(error) }
            await notifications?.reconcile(store.cache, freshness: store.freshness)
        } else {
            await checkLocalHealth()
        }
        coordinator?.updateAttention()
    }

    func reloadReviews() throws {
        let requests = store?.cache.requests ?? [:]
        reviews = reviews.filter { requests[$0.key] != nil }
        var firstError: Error?
        for review in reviews.values {
            do {
                try review.reload()
            } catch {
                firstError = firstError ?? error
            }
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
        _ invitation: PairingInvitation, offer: PairingOffer, device: String, notifications: Bool
    ) async throws {
        guard !preview, !joining, !switching else { throw CancellationError() }
        joining = true
        defer { joining = false }
        do {
            try await exchange(invitation, offer: offer, device: device,
                               notifications: notifications)
        } catch {
            coordinator?.openQueuedLinks()
            throw error
        }
    }

    private func exchange(
        _ invitation: PairingInvitation, offer: PairingOffer, device: String, notifications: Bool
    ) async throws {
        try verify(offer)
        let pair = try await invitation.exchange(offer, device: device, saved: sessions.transport)
        try Task.checkCancellation()
        let saved = SavedAccount(id: pair.accountId, name: pair.accountDisplayName,
                                 endpoint: invitation.endpoint, key: pair.publicKeyEd25519)
        do {
            try sessions.authorize(pair.token, for: saved.id, at: saved.endpoint, key: saved.key)
            try NotificationController.recordPairing(account: saved.id, device: .installed(),
                                                     enabled: notifications)
            await pushTransports.removeValue(forKey: saved.id)?.stop()
            try save([saved] + accounts.filter { $0.id != saved.id })
            try await activate(saved)
            guard current?.id == saved.id, store != nil else { throw PairingProblem.save }
        } catch {
            throw PairingProblem.save
        }
    }

    func finishPairing(_ enabled: Bool) async {
        guard let current, let store else { return }
        confirmation = "Connected to \(current.name)"
        Task { await refresh() }
        joining = true
        await notifications?.paired(enabled: enabled, foreground: coordinator?.panel.active == true)
        joining = false
        if self.store === store, coordinator?.panel.surface.page == .pairing {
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

    func activate(_ account: SavedAccount) async throws {
        guard !preview else { throw InboxError.invalidAction("Preview cannot switch accounts.") }
        requested = account
        guard !switching else { return }
        switching = true
        defer { switching = false }
        while let next = requested {
            requested = nil
            do {
                await notifications?.leaveAccount()
                try reset()
                try await sessions.activate(next.id, endpoint: next.endpoint, key: next.key)
                try commit(next)
            } catch {
                guard requested != nil else { throw error }
            }
        }
    }

    private func commit(_ account: SavedAccount) throws {
        let attachments = try sessions.transport.map {
            try AttachmentStore(transport: $0, byteLimit: .max)
        }
        try save([account] + accounts.filter { $0.id != account.id })
        current = account
        store = sessions.inbox
        media = attachments
        notifications = try sessions.transport.flatMap { transport in
            try alerts.map { client in
                try MacNotificationController(
                    client: client, transport: transport, deviceId: .installed(),
                    transportFor: { [weak self] in self?.pushTransport(for: $0) }
                )
            }
        }
        if !joining {
            coordinator?.openQueuedLinks()
            Task { [notifications] in await notifications?.reconnect() }
        }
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
        guard !joining, let account = accounts.first(where: { $0.id == id }) else { return }
        do { try await activate(account) } catch { return accountFailed(error) }
        await refresh()
    }

    func revoke() async {
        do { try await revokeCurrent() } catch { accountFailed(error) }
    }

    private func accountFailed(_ error: any Error) {
        message = error.localizedDescription
        coordinator?.settings()
    }

    private func revokeCurrent() async throws {
        guard let current, !switching, !joining else { return }
        await notifications?.disconnect()
        try reset()
        await pushTransports.removeValue(forKey: current.id)?.stop()
        try sessions.revoke(current.id)
        try save(accounts.filter { $0.id != current.id })
        if let next = accounts.first {
            try await activate(next)
        }
        await refresh()
    }

    private func save(_ list: [SavedAccount]) throws {
        try UserDefaults.standard.set(JSONEncoder().encode(list), forKey: "accounts")
        accounts = list
    }

    private func report(_ error: any Error) {
        if !(error is URLError) {
            message = String(describing: error)
        }
    }

    private func reset() throws {
        try sessions.close()
        summaries.clear()
        if !joining {
            coordinator?.resetSurfaces()
        }
        confirmation = nil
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

@MainActor @Observable
final class MacServiceHelperController {
    private let preview: Bool
    @ObservationIgnored private var stdinPipe: Pipe?
    private var process: Process?
    var available: Bool {
        let url = Bundle.main.bundleURL.appending(path: "Contents/Helpers/meatbox")
        return !preview && FileManager.default.isExecutableFile(atPath: url.path)
    }

    var running: Bool {
        process != nil
    }

    var network = false
    var problem: String?

    init(preview: Bool) {
        self.preview = preview
    }

    deinit {
        try? stdinPipe?.fileHandleForWriting.close()
    }

    func start() {
        guard !preview, !running else { return }
        let helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/meatbox")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            problem = "Embedded meatbox helper is not bundled in this build"; return
        }
        let task = Process()
        task.executableURL = helper
        task.arguments = ["serve", "--bind", network ? "0.0.0.0:7420" : "127.0.0.1:7420",
                          "--exit-on-stdin-eof"]
        let pipe = Pipe()
        task.standardInput = pipe
        defer { try? pipe.fileHandleForReading.close() }
        task.terminationHandler = { [weak self] task in
            Task { @MainActor in self?.exited(task) }
        }
        do {
            try task.run()
            stdinPipe = pipe
            process = task
            problem = nil
        } catch {
            try? pipe.fileHandleForWriting.close()
            problem = error.localizedDescription
        }
    }

    func stop() {
        try? stdinPipe?.fileHandleForWriting.close()
        stdinPipe = nil
        if process?.isRunning == true {
            process?.terminate()
        }
    }

    private func exited(_ task: Process) {
        guard process === task else { return }
        let unexpected = stdinPipe != nil
        stop()
        process = nil
        if unexpected {
            problem = "Service stopped. Check the helper and port 7420."
        }
    }
}
