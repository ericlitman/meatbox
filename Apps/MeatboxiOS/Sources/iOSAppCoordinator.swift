import MeatboxCore
import SwiftUI
@preconcurrency import UserNotifications

typealias InboxAccount = ServerAccount

@MainActor @Observable
final class IOSAppCoordinator {
    let credentials: KeychainCredentialStore?
    let storage: AppGroupStorage?
    let storageError: String?
    let summaries = InboxRowSummaries()
    let approval = PairingApproval()
    let enrollment: OwnerEnrollment?
    var discoveredServers: [ServerCandidate] = []
    let sessions: AccountSessionManager?
    @ObservationIgnored lazy var alerts = AppleNotificationCenter(
        UNUserNotificationCenter.current(),
        register: { UIApplication.shared.registerForRemoteNotifications() }
    )
    let cloudAlerts = CloudAlertController(
        register: { UIApplication.shared.registerForRemoteNotifications() }
    )
    @ObservationIgnored let cloudInbox = CloudInbox()
    private(set) var accounts: [InboxAccount]
    var cloudAccounts: [InboxAccount] = []
    private(set) var starting = true
    var demo: InboxStore?
    var interactiveDemo = false
    var openingSample = false
    var returnedFromSample = false
    var unsupported: [UnsupportedEnvelope] = []
    private(set) var notifications: IOSNotificationController?
    var attachments: AttachmentStore?
    @ObservationIgnored private(set) var activations = 0
    @ObservationIgnored var liveSync: LiveSyncSession?
    @ObservationIgnored var backgroundWakes: Set<Task<UIBackgroundFetchResult, Never>> = []
    @ObservationIgnored private var pushTransports: [AccountId: HTTPInboxTransport] = [:]
    @ObservationIgnored var sample = SampleSessionState()
    var foreground: Task<Void, Never>?
    private(set) var joining = false
    var enrollingAutomatically = false
    private var queuedLink: URL?
    var accountEpoch: UInt64 = 0
    var launchTap: NotificationEvent?
    let readerSurface = UUID()
    var path: [RequestId] = []
    var settings = false
    var pairing = false
    var pairingFormInUse = false
    var pairingLink = ""
    var confirmation: String?
    var error: String?

    var inbox: InboxStore? {
        demo ?? sessions?.inbox
    }

    var accountId: AccountId? {
        sessions?.activeTransport?.accountId ?? demo?.cache.requests.values
            .first?.authority.recipientId
    }

    init() {
        let application = UIApplication.shared
        SharedFileLock.registerBackgroundGuard {
            IOSBackgroundWriteGuard.start(application)
        }
        do {
            let raw = Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier")
            let storage = try AppGroupStorage.resolve(
                declaredGroup: AppGroupStorage.declaredIdentifier(from: raw),
                containerURL: FileManager.default
                    .containerURL(forSecurityApplicationGroupIdentifier:),
                legacyRoot: .applicationSupportDirectory, allowMigration: true
            )
            accounts = try storage.loadAccounts()
            cloudAccounts = (try? storage.loadCloudAccounts()) ?? []
            self.storage = storage
            storageError = nil
            try? EnrollmentKeychain.migrateAll()
            let credentials = KeychainCredentialStore(root: storage.root)
            self.credentials = credentials
            enrollment = OwnerEnrollment(root: storage.root)
            sessions = AccountSessionManager(root: storage.root, credentials: credentials)
        } catch {
            storage = nil
            storageError = error.localizedDescription
            accounts = []
            credentials = nil
            enrollment = nil
            sessions = nil
            starting = false
            self.error = error.localizedDescription
        }
    }

    func open(_ url: URL?) {
        guard storageError == nil else { return }
        if joining {
            queuedLink = url ?? queuedLink
            return
        }
        foreground?.cancel()
        foreground = Task {
            defer {
                if !Task.isCancelled {
                    starting = false
                    startLiveSync()
                }
            }
            do {
                try await restore(for: url)
                try Task.checkCancellation()
                if let url {
                    launchTap = nil
                    try await route(url)
                } else {
                    await openLaunchTap()
                }
            } catch where !Task.isCancelled {
                self.error = url == nil ? "Couldn’t load this inbox." :
                    "This link is unavailable. Check the account and refresh the inbox."
            } catch {}
        }
    }

    func route(_ url: URL) async throws {
        guard storageError == nil else { throw CancellationError() }
        if url.scheme?.lowercased() == "meatbox", url.host()?.lowercased() == "pair" {
            if interactiveDemo || openingSample {
                leaveSampleInbox()
            } else if demo != nil {
                return
            }
            pairingLink = url.absoluteString
            settings = false
            pairing = true
            return
        }
        let target = try InboxActionController.parseRequestLink(url)
        var epoch = accountEpoch
        if interactiveDemo || openingSample || accountId != target.accountId || inbox == nil {
            guard let matching = allAccounts.first(where: { $0.id == target.accountId }) else {
                throw InboxError.wrongAccount
            }
            leaveSampleInbox()
            epoch = try await switchAccount(matching)
        }
        guard let inbox, accountId == target.accountId else { throw InboxError.wrongAccount }
        await refresh()
        guard !Task.isCancelled, epoch == accountEpoch, accountId == target.accountId,
              inbox === self.inbox, let request = inbox.cache.requests[target.requestId],
              request.authority.recipientId == target.accountId, request.revision.state != .staged
        else { throw InboxError.wrongAccount }
        settings = false
        pairing = false
        path = [target.requestId]
    }
}

extension IOSAppCoordinator {
    func join(
        _ invitation: PairingInvitation, offer: PairingOffer, device: String
    ) async throws {
        guard storageError == nil, !joining, demo == nil,
              !openingSample else { throw CancellationError() }
        joining = true
        do {
            try await exchange(invitation, offer: offer, device: device)
            joining = false
        } catch {
            joining = false
            openQueuedLink()
            throw error
        }
    }

    private func exchange(
        _ invitation: PairingInvitation, offer: PairingOffer, device: String
    ) async throws {
        guard let sessions, let enrollment else { throw CancellationError() }
        pairing = true
        let epoch = accountEpoch
        try await verify(offer)
        let paired = try await invitation.exchange(offer, device: device, saved: sessions.transport)
        try Task.checkCancellation()
        guard epoch == accountEpoch else { throw CancellationError() }
        let account = InboxAccount(id: paired.accountId, name: paired.accountDisplayName,
                                   endpoint: invitation.endpoint, key: paired.publicKeyEd25519)
        do {
            try await enrollment.authorize(account, credentialId: paired.credentialId,
                                           token: paired.token)
            await pushTransports.removeValue(forKey: account.id)?.stop()
            accountEpoch += 1
            cancelForeground()
            accounts = [account] + accounts.filter { $0.id != account.id }
            try persist()
            try await activate(account)
            guard accountId == account.id, inbox != nil else { throw PairingProblem.save }
        } catch {
            throw PairingProblem.save
        }
    }

    func finishPairing() {
        guard let account = accounts.first, inbox != nil else { return }
        confirmation = "Connected to \(account.name) · \(account.endpoint.serverHost)"
        Task { await refresh() }
        openQueuedLink()
    }

    private func cancelForeground() {
        foreground?.cancel()
        starting = false
    }

    private func openQueuedLink() {
        guard let link = queuedLink else { return }
        queuedLink = nil
        open(link)
    }

    func cancelPairing() {
        pairing = false
        Task { await refresh() }
    }

    func repair() {
        settings = false
        pairing = true
    }

    @discardableResult func refresh(for event: NotificationEvent? = nil) async -> Bool {
        guard storageError == nil, let inbox else { return false }
        do {
            try await inbox.refresh(for: event)
        } catch { return false }
        guard self.inbox === inbox else { return false }
        await synced(inbox)
        return self.inbox === inbox
    }

    func select(_ account: InboxAccount) async throws {
        guard storageError == nil, !joining else { return }
        cancelForeground()
        _ = try await switchAccount(account)
    }

    func switchAccount(_ account: InboxAccount) async throws -> UInt64 {
        accountEpoch += 1
        let epoch = accountEpoch
        try await activate(account)
        try adopt(account, epoch: epoch)
        return epoch
    }

    private func adopt(_ account: InboxAccount, epoch: UInt64) throws {
        guard epoch == accountEpoch, accountId == account.id, inbox != nil else {
            throw CancellationError()
        }
        if accounts.contains(where: { $0.id == account.id }) {
            accounts = [account] + accounts.filter { $0.id != account.id }
        } else {
            cloudAccounts = [account] + cloudAccounts.filter { $0.id != account.id }
        }
        try persist()
        settings = false
    }

    func activate(_ account: InboxAccount) async throws {
        guard let sessions else { throw CancellationError() }
        activations += 1
        defer {
            activations -= 1
            startLiveSync()
        }
        approval.stop()
        path = []
        confirmation = nil
        stopSyncing()
        await notifications?.leaveAccount()
        try Task.checkCancellation()
        interactiveDemo = false
        openingSample = false
        returnedFromSample = false
        demo = nil
        unsupported = []
        notifications = nil
        attachments = nil
        summaries.clear()
        if accounts.contains(where: { $0.id == account.id }) {
            try await sessions.activate(
                account.id, endpoint: account.endpoint, key: account.key,
                forgetRelayed: { [cloudInbox] in try await cloudInbox?.forget($0) }
            )
        } else if let cloudInbox {
            let transport = CloudInboxTransport(cloudInbox, account: account.id)
            try await sessions.activate(account.id, transport: transport)
        }
        attachments = sessions.inbox?.attachments
        let push = sessions.activeTransport as? any PushInboxTransport
        notifications = try push.flatMap { transport in
            try IOSNotificationController(
                client: alerts, transport: transport, deviceId: .installed(),
                app: self, transportFor: { [weak self] in self?.pushTransport(for: $0) }
            )
        }
        monitorApprovals()
        Task { [notifications] in await notifications?.reconnect() }
    }

    private func pushTransport(for id: AccountId) -> HTTPInboxTransport? {
        guard let storage, let credentials else { return nil }
        if let cached = pushTransports[id] {
            return cached
        }
        guard let saved = accounts.first(where: { $0.id == id }),
              let transport = try? HTTPInboxTransport(
                  endpoint: saved.endpoint,
                  account: AccountDirectory(root: storage.root, accountId: id),
                  publicKeyEd25519: saved.key, credentials: credentials
              ) else { return nil }
        pushTransports[id] = transport
        return transport
    }
}

extension IOSAppCoordinator {
    func revoke(_ account: InboxAccount) async throws {
        guard let sessions, !joining, demo == nil else { return }
        accountEpoch += 1
        if account.id == accountId {
            approval.stop()
            cancelForeground()
            path = []
            summaries.clear()
            stopSyncing()
            await withdrawRelayedAnswers()
            await notifications?.disconnect()
            notifications = nil
            attachments = nil
        }
        if let transport = pushTransports.removeValue(forKey: account.id) {
            await transport.stop()
        }
        try sessions.revoke(account.id)
        SyncedEnrollmentStore.dismiss(account.id)
        accounts.removeAll { $0.id == account.id }
        cloudAccounts.removeAll { $0.id == account.id }
        try persist()
        if inbox == nil {
            if let next = allAccounts.first {
                try await activate(next)
            }
            settings = false
            await refresh()
        }
    }

    func replaceEndpoint(_ account: InboxAccount) {
        guard storageError == nil,
              let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        accounts[index] = account
        do { try persist() } catch { self.error = PairingProblem.save.message }
    }

    private func persist() throws {
        guard let storage else { throw CancellationError() }
        cloudAccounts.removeAll { cloud in accounts.contains { $0.id == cloud.id } }
        try storage.saveAccounts(accounts)
        try storage.saveCloudAccounts(cloudAccounts)
    }

    func requestApproval(
        _ account: ServerAccount, display: @escaping @MainActor @Sendable (String) -> Void
    ) async throws {
        guard let enrollment, !joining, demo == nil, !openingSample, accounts.isEmpty,
              account.matches(discoveredServers) else { throw PairingProblem.changed }
        joining = true
        defer {
            joining = false
            openQueuedLink()
        }
        try await enrollment.requestApproval(account, device: UIDevice.current.name,
                                             display: display)
        try await selectDiscovered(account)
    }

    func selectDiscovered(_ account: ServerAccount) async throws {
        guard let enrollment else { throw CancellationError() }
        try Task.checkCancellation()
        accounts = [account]
        try persist()
        try await activate(account)
        enrollment.finish(account.id)
        pairing = false
    }
}
