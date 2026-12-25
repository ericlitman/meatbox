import Foundation
import os

public struct NotificationServiceContent: Equatable, Sendable {
    public let title: String
    public let body: String
    public let badge: Int?
    public let keepSound: Bool
    public let event: Data?

    public init(
        title: String, body: String, badge: Int?, keepSound: Bool, event: Data? = nil
    ) {
        self.title = title
        self.body = body
        self.badge = badge
        self.keepSound = keepSound
        self.event = event
    }
}

public enum NotificationServiceResult: Equatable, Sendable {
    case original
    case replacement(NotificationServiceContent)

    static let neutralFallback = Self.replacement(NotificationServiceContent(
        title: "Meatbox", body: "Open Meatbox to check for updates.", badge: nil, keepSound: false
    ))
}

public final class NotificationServiceDelivery: Sendable {
    public typealias Handler = @Sendable (NotificationServiceResult) -> Void

    private struct State {
        var handler: Handler?
        var bestAttempt = NotificationServiceResult.neutralFallback
        var tasks: [Task<Void, Never>] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    public init(
        bestAttempt: NotificationServiceResult? = nil,
        handler: @escaping Handler
    ) {
        state = OSAllocatedUnfairLock(initialState: State(
            handler: handler, bestAttempt: bestAttempt ?? .neutralFallback
        ))
    }

    public func start(
        budget: Duration = .seconds(25),
        work: @escaping @MainActor @Sendable (ContinuousClock.Instant) async
            -> NotificationServiceResult
    ) {
        let limit = ContinuousClock.now.advanced(by: budget)
        state.withLock { state in
            guard state.handler != nil else { return }
            let deadline = Task.detached {
                do { try await Task.sleep(until: limit) } catch { return }
                self.expire()
            }
            let worker = Task { @MainActor in
                guard !Task.isCancelled else { return }
                let content = await work(limit)
                self.complete(with: content)
            }
            state.tasks = [deadline, worker]
        }
    }

    func updateBestAttempt(_ content: NotificationServiceResult) {
        state.withLock { $0.bestAttempt = content }
    }

    public func expire() {
        complete(with: nil)
    }

    func complete(with content: NotificationServiceResult?) {
        let claimed = state.withLock { state -> State in
            let previous = state
            state = State()
            return previous
        }
        claimed.tasks.forEach { $0.cancel() }
        claimed.handler?(content ?? claimed.bestAttempt)
    }
}

@MainActor
public struct NotificationServiceProcessor {
    private static let log = Logger(subsystem: "Meatbox", category: "NotificationService")
    private let storage: () throws -> AppGroupStorage
    private let credentials: (URL) -> any CredentialStore
    private let transport: (ServerAccount, AccountDirectory, any CredentialStore) throws
        -> any InboxTransport
    private let probes: CardReadinessProbes?
    private let readinessCap: Duration
    private let now: () -> Date

    public init() {
        self.init(storage: Self.defaultStorage,
                  credentials: { KeychainCredentialStore(root: $0) },
                  transport: { saved, account, keys in
                      try HTTPInboxTransport(endpoint: saved.endpoint, account: account,
                                             publicKeyEd25519: saved.key, credentials: keys)
                  })
    }

    private nonisolated static func defaultStorage() throws -> AppGroupStorage {
        let raw = Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier")
        guard let group = AppGroupStorage.declaredIdentifier(from: raw)
        else { throw InboxError.wrongAccount }
        return try AppGroupStorage.resolve(
            declaredGroup: group, containerURL: FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier:),
            legacyRoot: .applicationSupportDirectory, allowMigration: false
        )
    }

    public nonisolated static func cloudAlertFallback(
        title: String, body: String
    ) -> NotificationServiceResult {
        let silent = (try? defaultStorage())?.alertsAreSilent ?? false
        return .replacement(NotificationServiceContent(
            title: title, body: body, badge: nil, keepSound: !silent
        ))
    }

    init(
        storage: @escaping () throws -> AppGroupStorage,
        credentials: @escaping (URL) -> any CredentialStore,
        transport: @escaping (ServerAccount, AccountDirectory, any CredentialStore) throws
            -> any InboxTransport,
        probes: CardReadinessProbes? = nil, readinessCap: Duration = .seconds(20),
        now: @escaping () -> Date = Date.init
    ) {
        self.storage = storage
        self.credentials = credentials
        self.transport = transport
        self.probes = probes
        self.readinessCap = readinessCap
        self.now = now
    }

    public func silences(_ alert: CloudAlertContent?) -> Bool {
        guard let storage = try? storage() else { return false }
        if storage.alertsAreSilent {
            return true
        }
        guard let alert,
              let alert = try? JSONDecoder().decode(CloudAlertEvent.self, from: alert.event)
        else { return false }
        let account = AccountDirectory(root: storage.root, accountId: alert.event.accountId)
        let file = account.directory.appending(component: "inbox.json")
        guard let cache = try? account.loadInbox(at: file) else { return false }
        return cache.silences(alert.event.requestId, in: alert.projectId, at: now())
    }

    public func processCloudAlert(
        fallbackTitle: String, fallbackBody: String, delivery: NotificationServiceDelivery,
        fetch: @Sendable () async throws -> CloudAlertContent?
    ) async -> NotificationServiceResult {
        let fallback = NotificationServiceContent(
            title: fallbackTitle, body: fallbackBody, badge: nil, keepSound: !silences(nil)
        )
        delivery.updateBestAttempt(.replacement(fallback))
        do {
            guard let alert = try await fetch() else {
                return .replacement(fallback)
            }
            return .replacement(NotificationServiceContent(
                title: alert.title, body: alert.body, badge: nil,
                keepSound: !silences(alert), event: alert.event
            ))
        } catch {
            if Task.isCancelled {
                return .replacement(fallback)
            }
            CloudKitAlerts.log.error("Reading an alert failed: \(error)")
            if CloudKitAlerts.isDeleted(error) {
                return .replacement(NotificationServiceContent(
                    title: fallbackTitle, body: "No longer active", badge: nil, keepSound: false
                ))
            }
            return .replacement(fallback)
        }
    }

    public func process(
        _ event: NotificationEvent?, delivery: NotificationServiceDelivery,
        until limit: ContinuousClock.Instant
    ) async -> NotificationServiceResult {
        do {
            guard let event else { return .neutralFallback }
            let storage = try storage()
            guard storage.isPublished else { return .original }
            guard let saved = try storage.loadAccounts().first(where: { $0.id == event.accountId })
            else { return .neutralFallback }
            let keys = credentials(storage.root)
            guard let token = try keys.token(for: saved.id), !token.isEmpty
            else { return .neutralFallback }
            let isPaired: @Sendable () throws -> Bool = {
                try storage.loadAccounts().contains { $0.id == saved.id }
                    && keys.token(for: saved.id) == token
            }
            let isActive: @Sendable () throws -> Bool = {
                try storage.loadAccounts().first?.id == saved.id
                    && keys.token(for: saved.id) == token
            }
            guard try isActive() else { return .original }
            let account = AccountDirectory(root: storage.root, accountId: saved.id,
                                           commitGuard: isActive)
            delivery.updateBestAttempt(.original)
            guard let client = try? transport(saved, account, keys) else { return .original }
            let result = try? await prepare(event, account: account, client: client,
                                            delivery: delivery, until: limit)
            await (client as? HTTPInboxTransport)?.stop()
            if let result {
                return .replacement(result)
            }
            return try isPaired() ? .original : .neutralFallback
        } catch {
            return .neutralFallback
        }
    }

    private func prepare(
        _ event: NotificationEvent, account: AccountDirectory, client: any InboxTransport,
        delivery: NotificationServiceDelivery, until limit: ContinuousClock.Instant
    ) async throws -> NotificationServiceContent? {
        let engine = try SyncEngine(account: account, transport: client, settleOutgoing: false)
        try await engine.pullOnly()
        let store = InboxStore(engine: engine)
        try await store.reload()
        guard store.cache.coversCursorAndVersion(of: event) else { return nil }
        let first = content(for: event, in: store)
        guard first.keepSound else { return first }
        delivery.updateBestAttempt(.replacement(first))
        let readiness = try CardReadinessCoordinator(
            probes: probes ?? Self.serviceProbes(client),
            deadline: min(ContinuousClock.now.duration(to: limit), readinessCap)
        )
        let result = await readiness.waitUntilReady(for: event, in: store,
                                                    activeAccountId: account.accountId)
        if result == .timedOut {
            Self.log.notice("Card readiness timed out")
        }
        try Task.checkCancellation()
        try await store.reloadFromDisk()
        guard store.cache.coversCursorAndVersion(of: event) else { return nil }
        return content(for: event, in: store)
    }

    static func serviceProbes(_ client: any InboxTransport) throws -> CardReadinessProbes {
        let summaries = InboxRowSummaries()
        let files = try (client as? HTTPInboxTransport).map {
            try AttachmentStore(transport: $0, byteLimit: .max, isolatedPartials: true)
        }
        return CardReadinessProbes(prepareSummary: { id, store in
            let result = await summaries.waitUntilReady(for: id, in: store, single: true)
            log.notice("Summary: \(result.rawValue, privacy: .public)")
        }, prepareThumbnail: { id, store in
            guard let files,
                  let row = store.unfilteredProjection[.toAnswer].first(where: { $0.id == id }),
                  let media = row.thumbnailMedia(in: try? store.request(for: row)),
                  media.byteSize.value <= 10 * 1024 * 1024 else { return }
            let lease = try await files.lease(for: media)
            try withExtendedLifetime(lease) {
                _ = try VerifiedImage.decode(lease.url, media: media, maxPixelSize: 156)
            }
        })
    }

    private func content(
        for event: NotificationEvent, in store: InboxStore
    ) -> NotificationServiceContent {
        let now = now()
        let cache = store.cache
        let badge = NotificationPolicyEngine.reconciliation(
            cache: cache, freshness: store.freshness, accountId: event.accountId,
            delivered: [:], now: now
        ).badge
        if let copy = NotificationPolicyEngine.alertCopy(
            for: event, activeAccountId: event.accountId, cache: cache, allowArtifacts: true,
            now: now
        ) {
            return NotificationServiceContent(title: copy.title, body: copy.body,
                                              badge: badge, keepSound: true)
        }
        let request = cache.requests[event.requestId]
        let copy = request.map {
            $0.presentation.notificationCopy(artifact: $0.revision.state == .reference)
        }
        let body = switch request?.revision.state {
        case .answered: "Already answered"
        case .expired: "Decision expired"
        case .cancelled: "Decision cancelled"
        case .superseded: "Decision updated"
        default:
            if let request, let expiry = request.revision.expiresAt, expiry.date <= now {
                "Decision expired"
            } else if let request, request.isUpdate(to: event) {
                "Decision updated"
            } else if cache.journal.contains(where: { $0.answers(event.requestId) }) {
                "Already answered"
            } else if let copy, [.open, .reference].contains(request?.revision.state) {
                copy.body
            } else {
                "No longer active"
            }
        }
        return NotificationServiceContent(title: copy?.title ?? "Meatbox", body: body,
                                          badge: badge, keepSound: false)
    }
}

private extension PendingSubmission {
    func answers(_ id: RequestId) -> Bool {
        switch operation {
        case .answer, .correct: requestId == id
        case .askBack, .stopWaiting: false
        }
    }
}

private extension DecisionRequest {
    func isUpdate(to event: NotificationEvent) -> Bool {
        revision.revision != event.revision || revision.updatedAt != event.updatedAt
    }
}
