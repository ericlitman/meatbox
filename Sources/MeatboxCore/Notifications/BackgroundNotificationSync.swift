import Foundation

public enum BackgroundNotificationResult: Equatable, Sendable {
    case newData
    case noData
    case failed
}

@MainActor
public struct BackgroundNotificationSync {
    private let storage: () throws -> AppGroupStorage
    private let credentials: (URL) -> any CredentialStore
    private let transport: (ServerAccount, AccountDirectory, any CredentialStore) throws
        -> any InboxTransport
    private let center: any NotificationCenterClient
    private let now: () -> Date
    private let shouldCommit: (AccountId) -> Bool

    public init(
        center: any NotificationCenterClient,
        storage: @escaping () throws -> AppGroupStorage,
        credentials: @escaping (URL) -> any CredentialStore,
        transport: @escaping (ServerAccount, AccountDirectory, any CredentialStore) throws
            -> any InboxTransport,
        now: @escaping () -> Date = Date.init,
        shouldCommit: @escaping (AccountId) -> Bool = { _ in true }
    ) {
        self.center = center
        self.storage = storage
        self.credentials = credentials
        self.transport = transport
        self.now = now
        self.shouldCommit = shouldCommit
    }

    public func run() async -> BackgroundNotificationResult {
        guard let storage = try? storage(), storage.isPublished else { return .noData }
        guard let saved = try? storage.loadAccounts().first else { return .noData }
        let keys = credentials(storage.root)
        let token: String
        do {
            guard let value = try keys.token(for: saved.id), !value.isEmpty else {
                return .noData
            }
            token = value
        } catch {
            return .noData
        }
        do {
            let isActive: @Sendable () throws -> Bool = {
                try storage.loadAccounts().first?.id == saved.id &&
                    keys.token(for: saved.id) == token
            }
            guard shouldCommit(saved.id) else { return .noData }
            let account = AccountDirectory(
                root: storage.root, accountId: saved.id, commitGuard: isActive
            )
            let client = try transport(saved, account, keys)
            do {
                let engine = try SyncEngine(
                    account: account,
                    transport: client,
                    settleOutgoing: false
                )
                try await engine.pullOnly()
                let (cache, freshness) = try await engine.current()
                guard shouldCommit(saved.id), try isActive() else {
                    await (client as? HTTPInboxTransport)?.stop()
                    return .noData
                }
                await reconcile(cache, freshness: freshness, account: saved.id)
                await downloadBriefs(from: cache, over: client) {
                    (try? shouldCommit(saved.id) && isActive()) == true
                }
                await (client as? HTTPInboxTransport)?.stop()
                return .newData
            } catch {
                await (client as? HTTPInboxTransport)?.stop()
                return .failed
            }
        } catch { return .failed }
    }

    private func reconcile(
        _ cache: InboxCache, freshness: SyncFreshness, account: AccountId
    ) async {
        let delivered = await center.delivered()
        let changes = NotificationPolicyEngine.reconciliation(
            cache: cache, freshness: freshness, accountId: account,
            delivered: delivered, now: now()
        )
        center.remove(changes.remove)
        if let count = changes.badge {
            await center.setBadge(count)
        }
    }

    private func downloadBriefs(
        from cache: InboxCache, over client: any InboxTransport, while allowed: () -> Bool
    ) async {
        guard let http = client as? HTTPInboxTransport,
              let store = try? AttachmentStore(transport: http, byteLimit: .max) else { return }
        for media in cache.waitingBriefs(now: now()) {
            guard !Task.isCancelled, allowed() else { return }
            _ = await store.downloadEarly(media)
        }
    }
}
