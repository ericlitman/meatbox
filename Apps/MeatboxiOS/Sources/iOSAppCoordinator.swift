import MeatboxCore
import SwiftUI

struct InboxAccount: Codable, Identifiable {
    let id: AccountId
    let name: String
    let endpoint: URL
    let key: String
}

@MainActor @Observable
final class IOSAppCoordinator {
    private let credentials = KeychainCredentialStore(root: .applicationSupportDirectory)
    let sessions: AccountSessionManager
    private(set) var accounts: [InboxAccount]
    private(set) var starting = true
    private(set) var demo: InboxStore?
    private(set) var unsupported: [UnsupportedEnvelope] = []
    private(set) var notifications: IOSNotificationController?
    private(set) var attachments: AttachmentStore?
    @ObservationIgnored private var pushTransports: [AccountId: HTTPInboxTransport] = [:]
    private var foreground: Task<Void, Never>?
    private(set) var joining = false
    private var accountEpoch: UInt64 = 0
    private var launchTap: NotificationEvent?
    private var followingRoutes = false
    let readerSurface = UUID()
    var path: [RequestId] = []
    var settings = false
    var pairingURL: URL?
    var pairingIssue: String?
    var error: String?

    var inbox: InboxStore? {
        demo ?? sessions.inbox
    }

    var accountId: AccountId? {
        sessions.transport?.accountId ?? demo?.cache.requests.values
            .first?.authority.recipientId
    }

    init() {
        sessions = AccountSessionManager(
            root: .applicationSupportDirectory,
            credentials: credentials
        )
        let data = UserDefaults.standard.data(forKey: "accounts") ?? Data()
        accounts = (try? JSONDecoder().decode([InboxAccount].self, from: data)) ?? []
    }

    func open(_ url: URL?) {
        foreground?.cancel()
        foreground = Task {
            defer { starting = false }
            do {
                if starting, inbox == nil {
                    let arguments = ProcessInfo.processInfo.arguments
                    let option = arguments.firstIndex(of: "--demo-fixtures")
                    if let index = option, arguments.indices.contains(index + 1) {
                        let fixtures = try FixtureInbox(path: arguments[index + 1])
                        unsupported = fixtures.unsupported
                        demo = try fixtures.store()
                    } else if let current = accounts.first {
                        try await activate(current)
                    }
                }
                try Task.checkCancellation()
                if let url {
                    try await route(url)
                } else if let inbox {
                    try? await inbox.refresh()
                }
            } catch where !Task.isCancelled {
                self.error = url == nil ? "Couldn’t load this inbox." :
                    "This link is unavailable. Check the account and refresh the inbox."
            } catch {}
        }
    }

    func route(_ url: URL) async throws {
        guard url.scheme == "meatbox" else { throw URLError(.badURL) }
        if url.host == "pair" {
            pairingURL = url
            settings = inbox != nil
            return
        }
        guard let accountId, let inbox else { throw InboxError.wrongAccount }
        let id = try InboxActionController.resolve(url, account: accountId)
        try? await inbox.refresh()
        try Task.checkCancellation()
        guard inbox === self.inbox, let request = inbox.cache.requests[id],
              request.authority.recipientId == accountId, request.revision.state != .staged
        else { throw InboxError.wrongAccount }
        settings = false
        path = [id]
    }

    func join(_ client: HTTPInboxTransport, code: PairingCode, offer: PairingOffer) {
        guard !joining else { return }
        joining = true
        pairingIssue = nil
        let epoch = accountEpoch
        Task {
            defer { joining = false }
            do {
                guard offer.expiresAt.instant > Date() else { throw URLError(.timedOut) }
                let paired = try await client.exchange(code, deviceName: UIDevice.current.name)
                try await commit(paired, offer: offer, epoch: epoch)
                let inbox = sessions.inbox
                foreground = Task { try? await inbox?.refresh() }
                await client.stop()
            } catch {
                pairingIssue = Self.pairingMessage(error)
            }
        }
    }

    private func commit(_ paired: PairedAccount, offer: PairingOffer, epoch: UInt64) async throws {
        guard paired.accountId == offer.accountId, paired.publicUrl == offer.publicUrl,
              paired.publicKeyEd25519 == offer.publicKeyEd25519,
              paired.credentialKind == offer.credentialKind
        else { throw InboxError.wrongAccount }
        if let known = accounts.first(where: { $0.id == paired.accountId }) {
            guard known.key == paired.publicKeyEd25519,
                  try await sessions.recognizes(paired.publicUrl, for: known.id,
                                                saved: known.endpoint, key: known.key)
            else { throw InboxError.wrongAccount }
        }
        guard epoch == accountEpoch else { throw CancellationError() }
        let account = InboxAccount(id: paired.accountId, name: paired.accountDisplayName,
                                   endpoint: paired.publicUrl, key: paired.publicKeyEd25519)
        try HTTPInboxTransport.authorize(
            paired.token, at: account.endpoint, key: account.key,
            account: AccountDirectory(root: .applicationSupportDirectory, accountId: account.id),
            credentials: credentials
        )
        accountEpoch += 1
        foreground?.cancel()
        try await activate(account)
        accounts = [account] + accounts.filter { $0.id != account.id }
        try persist()
        settings = pairingURL != nil
    }

    func select(_ account: InboxAccount) async throws {
        guard !joining else { return }
        accountEpoch += 1
        let epoch = accountEpoch
        foreground?.cancel()
        try await activate(account)
        try adopt(account, epoch: epoch)
        try? await inbox?.refresh()
    }

    private func adopt(_ account: InboxAccount, epoch: UInt64) throws {
        guard epoch == accountEpoch, accountId == account.id, inbox != nil else {
            throw CancellationError()
        }
        accounts = [account] + accounts.filter { $0.id != account.id }
        try persist()
        settings = pairingURL != nil
    }

    private func activate(_ account: InboxAccount) async throws {
        path = []
        demo = nil
        unsupported = []
        notifications = nil
        attachments = nil
        try await sessions.activate(account.id, endpoint: account.endpoint, key: account.key)
        attachments = try sessions.transport.map {
            try AttachmentStore(transport: $0, byteLimit: .max)
        }
        notifications = try sessions.transport.flatMap { transport in
            try IOSNotificationController(
                transport: transport, deviceId: .installed(),
                transportFor: { [weak self] in self?.pushTransport(for: $0) }
            )
        }
        if let notifications, let tap = launchTap {
            launchTap = nil
            await notifications.tapped(tap)
        }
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
        await notifications?.reconcile(store.cache, freshness: store.freshness)
        for request in store.cache.requests.values where request.revision.state.isTerminal {
            guard case .buildCheck = request.interaction,
                  DeviceCheckActivityController.pinned(request) else { continue }
            await DeviceCheckActivityController.reconcile(request, snapshot: nil)
        }
    }

    func followRoutes() async {
        guard !followingRoutes else { return }
        followingRoutes = true
        defer { followingRoutes = false }
        while let route = notifications?.consumeRoute() {
            await follow(route)
        }
    }

    private func follow(_ route: NotificationRoute) async {
        guard case .unavailable = route else {
            let inbox = inbox
            try? await inbox?.refresh()
            guard let inbox, inbox === self.inbox else { return }
            return show(route.confirmed(by: inbox.cache))
        }
        show(route)
    }

    private func show(_ route: NotificationRoute) {
        switch route {
        case let .review(id, _), let .receipt(id):
            settings = false
            path = [id]
        case let .unavailable(reason):
            error = reason.explanation
        }
    }

    func revoke(_ account: InboxAccount) async throws {
        guard !joining else { return }
        accountEpoch += 1
        if account.id == accountId {
            foreground?.cancel()
            path = []
            await notifications?.disconnect()
            notifications = nil
            attachments = nil
        }
        if let transport = pushTransports.removeValue(forKey: account.id) {
            await transport.stop()
        }
        try sessions.revoke(account.id)
        accounts.removeAll { $0.id == account.id }
        try persist()
        if inbox == nil {
            settings = false
        }
    }

    private func persist() throws {
        try UserDefaults.standard.set(JSONEncoder().encode(accounts), forKey: "accounts")
    }
}

extension IOSAppCoordinator {
    static func pairingMessage(_ error: Error) -> String {
        switch error {
        case InboxError.wrongAccount:
            "This code is for a different account or server than the one saved here."
        case URLError.timedOut: "This pairing code expired. Create a new one."
        case InboxError.rejected(401, _), InboxError.rejected(403, _),
             URLError.userAuthenticationRequired:
            "The server didn’t accept this pairing. Nothing on this iPhone changed."
        case let InboxError.rejected(status, code):
            "The server refused this pairing (\(status) \(code))."
        default: "Couldn’t connect. \(error.localizedDescription)"
        }
    }
}

extension Timestamp {
    var instant: Date {
        Date(timeIntervalSince1970: Double(unixSeconds) + Double(nanoseconds) / 1_000_000_000)
    }
}

extension MoneyAmount {
    var display: String {
        "\(currency.stringValue) \(amount.stringValue)"
    }
}
