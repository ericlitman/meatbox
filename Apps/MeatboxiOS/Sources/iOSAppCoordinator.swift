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
    private var foreground: Task<Void, Never>?
    var path: [RequestId] = []
    var settings = false
    var pairingURL: URL?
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
        guard url.host == "request", let accountId, let inbox else { throw InboxError.wrongAccount }
        let id: RequestId
        if url.pathComponents.count == 2 {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard query.allSatisfy({ $0.name == "account" && $0.value == accountId.stringValue })
            else { throw InboxError.wrongAccount }
            id = try RequestId(url.lastPathComponent)
        } else {
            id = try InboxActionController.resolve(url, account: accountId)
        }
        try await inbox.refresh()
        try Task.checkCancellation()
        guard inbox === self.inbox, let request = inbox.cache.requests[id],
              request.authority.recipientId == accountId, request.revision.state != .staged
        else { throw InboxError.wrongAccount }
        settings = false
        path = [id]
    }

    func join(_ paired: PairedAccount, offer: PairingOffer) async throws {
        guard paired.accountId == offer.accountId, paired.publicUrl == offer.publicUrl,
              paired.publicKeyEd25519 == offer.publicKeyEd25519,
              paired.credentialKind == offer.credentialKind,
              !accounts.contains(where: {
                  $0.id == paired.accountId && $0.key != paired.publicKeyEd25519
              }) else { throw InboxError.wrongAccount }
        let account = InboxAccount(id: paired.accountId, name: paired.accountDisplayName,
                                   endpoint: paired.publicUrl, key: paired.publicKeyEd25519)
        try sessions.close()
        try credentials.setToken(paired.token, for: account.id)
        try await select(account)
    }

    func select(_ account: InboxAccount) async throws {
        foreground?.cancel()
        try await activate(account)
        guard accountId == account.id, let inbox else { throw CancellationError() }
        accounts = [account] + accounts.filter { $0.id != account.id }
        try persist()
        settings = false
        try? await inbox.refresh()
    }

    private func activate(_ account: InboxAccount) async throws {
        path = []
        demo = nil
        unsupported = []
        try await sessions.activate(account.id, endpoint: account.endpoint, key: account.key)
    }

    func revoke(_ account: InboxAccount) throws {
        if account.id == accountId {
            foreground?.cancel()
            path = []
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
