import MeatboxCore
import SwiftUI
@preconcurrency import UserNotifications

typealias InboxAccount = ServerAccount

@MainActor @Observable
final class IOSAppCoordinator {
    private let credentials = KeychainCredentialStore(root: .applicationSupportDirectory)
    let summaries = InboxRowSummaries()
    let approval = PairingApproval()
    let enrollment = OwnerEnrollment(root: .applicationSupportDirectory)
    var discoveredServers: [ServerCandidate] = []
    let sessions: AccountSessionManager
    @ObservationIgnored lazy var alerts = AppleNotificationCenter(
        UNUserNotificationCenter.current(),
        register: { UIApplication.shared.registerForRemoteNotifications() },
        received: { [weak self] event in await self?.refresh(for: event) ?? false }
    )
    private(set) var accounts: [InboxAccount]
    private(set) var starting = true
    var demo: InboxStore?
    var interactiveDemo = false
    var openingSample = false
    var returnedFromSample = false
    var unsupported: [UnsupportedEnvelope] = []
    private(set) var notifications: IOSNotificationController?
    var attachments: AttachmentStore?
    @ObservationIgnored private var pushTransports: [AccountId: HTTPInboxTransport] = [:]
    @ObservationIgnored var sample = SampleSessionState()
    var foreground: Task<Void, Never>?
    private(set) var joining = false
    var enrollingAutomatically = false
    private var queuedLink: URL?
    var accountEpoch: UInt64 = 0
    private var launchTap: NotificationEvent?
    let readerSurface = UUID()
    var path: [RequestId] = []
    var settings = false
    var pairing = false
    var pairingLink = ""
    var confirmation: String?
    var error: String?

    var inbox: InboxStore? {
        demo ?? sessions.inbox
    }

    var accountId: AccountId? {
        sessions.transport?.accountId ?? demo?.cache.requests.values
            .first?.authority.recipientId
    }

    init() {
        sessions = AccountSessionManager(root: .applicationSupportDirectory,
                                         credentials: credentials)
        let data = UserDefaults.standard.data(forKey: "accounts") ?? Data()
        accounts = (try? JSONDecoder().decode([InboxAccount].self, from: data)) ?? []
    }

    func open(_ url: URL?) {
        if joining {
            queuedLink = url ?? queuedLink
            return
        }
        foreground?.cancel()
        foreground = Task {
            defer {
                if !Task.isCancelled {
                    starting = false
                }
            }
            do {
                if starting, inbox == nil, try !loadDemoFixtures() {
                    let target = url.flatMap { try? InboxActionController.parseRequestLink($0) }
                    let saved = accounts.contains { $0.id == target?.accountId }
                    if let current = accounts.first, !saved {
                        try await activate(current)
                    } else if url == nil {
                        try await discover([])
                    }
                }
                try Task.checkCancellation()
                if let url {
                    launchTap = nil
                    try await route(url)
                } else if let tap = launchTap, let notifications {
                    launchTap = nil
                    await notifications.tapped(tap)
                } else if inbox != nil {
                    await refresh()
                }
            } catch where !Task.isCancelled {
                self.error = url == nil ? "Couldn’t load this inbox." :
                    "This link is unavailable. Check the account and refresh the inbox."
            } catch {}
        }
    }

    func route(_ url: URL) async throws {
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
            guard let matching = accounts.first(where: { $0.id == target.accountId }) else {
                throw InboxError.wrongAccount
            }
            leaveSampleInbox()
            epoch = try await switchAccount(matching)
        }
        guard let inbox, accountId == target.accountId else { throw InboxError.wrongAccount }
        try? await inbox.refresh()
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
    func verify(_ offer: PairingOffer) async throws {
        guard let known = accounts.first(where: { $0.id == offer.accountId }) else { return }
        guard offer.publicKeyEd25519 == known.key,
              try await sessions.recognizes(offer.publicUrl, for: offer.accountId,
                                            saved: known.endpoint, key: known.key)
        else { throw PairingProblem.changed }
    }

    func join(
        _ invitation: PairingInvitation, offer: PairingOffer, device: String
    ) async throws {
        guard !joining, demo == nil, !openingSample else { throw CancellationError() }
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
        guard let inbox else { return false }
        do {
            try await inbox.refresh(for: event)
        } catch { return false }
        guard self.inbox === inbox else { return false }
        await synced(inbox)
        return self.inbox === inbox
    }

    func select(_ account: InboxAccount) async throws {
        guard !joining else { return }
        cancelForeground()
        _ = try await switchAccount(account)
        try? await inbox?.refresh()
    }

    private func switchAccount(_ account: InboxAccount) async throws -> UInt64 {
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
        accounts = [account] + accounts.filter { $0.id != account.id }
        try persist()
        settings = false
    }

    private func activate(_ account: InboxAccount) async throws {
        approval.stop()
        path = []
        confirmation = nil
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
        try await sessions.activate(account.id, endpoint: account.endpoint, key: account.key)
        attachments = try sessions.transport.map {
            try AttachmentStore(transport: $0, byteLimit: .max)
        }
        notifications = try sessions.transport.flatMap { transport in
            try IOSNotificationController(
                client: alerts, transport: transport, deviceId: .installed(),
                transportFor: { [weak self] in self?.pushTransport(for: $0) },
                store: sessions.inbox,
                refreshInbox: { [weak self, weak inbox = sessions.inbox] event in
                    guard let self, let inbox, self.inbox === inbox else { return false }
                    return await refresh(for: event)
                }
            )
        }
        monitorApprovals()
        Task { [notifications] in await notifications?.reconnect() }
    }

    func launched(from tap: NotificationEvent) {
        guard notifications == nil else { return }
        launchTap = tap
    }

    private func pushTransport(for id: AccountId) -> HTTPInboxTransport? {
        if let cached = pushTransports[id] {
            return cached
        }
        guard let saved = accounts.first(where: { $0.id == id }),
              let transport = try? HTTPInboxTransport(
                  endpoint: saved.endpoint,
                  account: AccountDirectory(root: .applicationSupportDirectory, accountId: id),
                  publicKeyEd25519: saved.key, credentials: credentials
              ) else { return nil }
        pushTransports[id] = transport
        return transport
    }

    func synced(_ store: InboxStore) async {
        guard store === inbox, demo == nil else { return }
        await refreshEndpoint()
        monitorApprovals()
        await notifications?.reconcile(store.cache, freshness: store.freshness)
        for request in store.cache.requests.values where request.revision.state.isTerminal {
            guard case .buildCheck = request.interaction,
                  DeviceCheckActivityController.pinned(request) else { continue }
            await DeviceCheckActivityController.reconcile(request, snapshot: nil)
        }
    }

    func followRoutes() {
        while let route = notifications?.consumeRoute() {
            follow(route)
        }
    }

    private func follow(_ route: NotificationRoute) {
        guard case .unavailable = route else {
            guard let inbox else { return }
            return show(route.confirmed(by: inbox.cache))
        }
        show(route)
    }

    private func show(_ route: NotificationRoute) {
        switch route {
        case let .review(id, _), let .receipt(id, _, _):
            settings = false
            pairing = false
            path = [id]
        case let .unavailable(reason):
            error = reason.explanation
        }
    }

    func revoke(_ account: InboxAccount) async throws {
        guard !joining, demo == nil else { return }
        accountEpoch += 1
        if account.id == accountId {
            approval.stop()
            cancelForeground()
            path = []
            summaries.clear()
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
        try persist()
        if inbox == nil {
            if let next = accounts.first {
                try await activate(next)
            }
            settings = false
            await refresh()
        }
    }

    func replaceEndpoint(_ account: InboxAccount) {
        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        accounts[index] = account
        do { try persist() } catch { self.error = PairingProblem.save.message }
    }

    private func persist() throws {
        try UserDefaults.standard.set(JSONEncoder().encode(accounts), forKey: "accounts")
    }

    func requestApproval(
        _ account: ServerAccount, display: @escaping @MainActor @Sendable (String) -> Void
    ) async throws {
        guard !joining, demo == nil, !openingSample, accounts.isEmpty,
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
        try Task.checkCancellation()
        accounts = [account]
        try persist()
        try await activate(account)
        enrollment.finish(account.id)
        pairing = false
        if !starting {
            Task { await refresh() }
        }
    }
}
