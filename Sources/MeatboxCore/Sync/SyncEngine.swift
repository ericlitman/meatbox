import Foundation

public enum SyncFreshness: Sendable {
    case unavailable, stale, live
}

public actor SyncEngine {
    public nonisolated let drafts: DraftFileStore
    public nonisolated let draftSync: DraftSyncCoordinator?
    private let account: AccountDirectory
    private let transport: any InboxTransport
    private let file: URL
    private var cache: InboxCache
    private var freshness: SyncFreshness
    private var syncing = false

    public init(account: AccountDirectory, transport: any InboxTransport) throws {
        guard transport.accountId == account.accountId else { throw InboxError.wrongAccount }
        self.account = account
        self.transport = transport
        let store = DraftFileStore(account: account)
        drafts = store
        draftSync = (transport as? any DraftTransport).map {
            DraftSyncCoordinator(store: store, transport: $0)
        }
        let url = account.directory.appending(component: "inbox.json")
        file = url
        let saved = try account.access { try account.load(InboxCache.self, at: url) }
        if let saved {
            guard saved.requests.values
                .allSatisfy({ $0.authority.recipientId == account.accountId })
            else { throw InboxError.wrongAccount }
        }
        cache = saved ?? InboxCache()
        freshness = saved?.cursor == nil ? .unavailable : .stale
    }

    public func current() throws -> (InboxCache, SyncFreshness) {
        try account.access { (cache, freshness) }
    }

    private func commit(_ next: InboxCache) throws {
        try account.access { try account.write(next, to: file) }
        cache = next
    }

    public func mute(_ project: ProjectId, muted: Bool) throws {
        var next = cache
        if muted {
            next.muted.insert(project)
        } else {
            next.muted.remove(project)
        }
        try commit(next)
    }

    public func snooze(_ id: RequestId, until: Date?) throws {
        var next = cache
        next.snoozed[id] = until
        try commit(next)
    }

    func enqueue(_ pending: PendingSubmission, request: DecisionRequest) throws {
        guard cache.requests[pending.requestId] == request, pending.requestId.isPathSegment,
              request.authority.recipientId == account.accountId,
              !cache.journal.contains(where: { $0.requestId == pending.requestId })
        else { throw InboxError.invalidAction("stale or pending") }
        guard !pending.isPermission else { throw InboxError.invalidAction("live confirmation") }
        var next = cache
        next.journal.append(pending)
        next.conflicts[pending.requestId] = nil
        try commit(next)
    }

    func confirm(_ pending: PendingSubmission, request: DecisionRequest) async throws {
        guard pending.isPermission, freshness == .live, !syncing,
              cache.requests[pending.requestId] == request, cache.journal.isEmpty
        else { throw InboxError.invalidAction("live confirmation") }
        syncing = true
        defer { syncing = false }
        var next = cache
        next.journal.append(pending)
        try commit(next)
        do {
            if let rejection = try await submit(pending) {
                throw rejection
            }
        } catch {
            freshness = cache.cursor == nil ? .unavailable : .stale
            throw error
        }
    }

    private func submit(_ pending: PendingSubmission) async throws -> (any Error)? {
        try account.access {}
        do {
            let receipt = try await transport.submit(pending)
            try Task.checkCancellation()
            var next = cache
            try next.accept(receipt, for: pending)
            try commit(next)
            return nil
        } catch {
            guard let (code, winner) = Self.permanentRejection(error) else { throw error }
            var next = cache
            next.reject(pending, code: code, winner: winner)
            try commit(next)
            return error
        }
    }

    private static func permanentRejection(_ error: any Error) -> (String, TerminalOutcome?)? {
        switch error {
        case let InboxError.conflict(code, _, winner): (code, winner)
        case let InboxError.rejected(status, code)
            where (400 ..< 500).contains(status) && ![401, 408, 429].contains(status):
            (code, nil)
        case URLError.badURL: ("invalid_request", nil)
        default: nil
        }
    }

    public func synchronize() async throws {
        try account.access {}
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        do {
            repeat {
                while let pending = cache.journal.first {
                    try Task.checkCancellation()
                    if pending.isPermission {
                        var next = cache
                        next.reject(pending, code: "confirmation_required", winner: nil)
                        try commit(next)
                    } else {
                        _ = try await submit(pending)
                    }
                }
                try await pull()
                if let draftSync {
                    for request in cache.requests.values {
                        try Task.checkCancellation()
                        try await draftSync.sync(request.identity.requestId,
                                                 revision: request.revision.revision)
                    }
                }
            } while !cache.journal.isEmpty
            try account.access {}
            freshness = .live
        } catch {
            freshness = cache.cursor == nil ? .unavailable : .stale
            throw error
        }
    }

    private func bootstrap() async throws {
        try account.access {}
        let snapshot = try await transport.snapshot()
        try Task.checkCancellation()
        var next = cache
        try next.reset(snapshot, account: account.accountId)
        for draft in snapshot.drafts {
            try drafts.receive(draft)
        }
        try commit(next)
    }

    private func pull() async throws {
        if cache.cursor == nil {
            try await bootstrap()
        }
        while let cursor = cache.cursor {
            try Task.checkCancellation()
            try account.access {}
            let page: SyncPage
            do {
                page = try await transport.changes(cursor: cursor)
            } catch InboxError.cursorExpired {
                try account.access {}
                try await bootstrap()
                continue
            }
            try Task.checkCancellation()
            let config = try await page.configVersion > (cache.configVersion ?? 0)
                ? transport.config(etag: nil)?.config : nil
            try Task.checkCancellation()
            var next = cache
            let updates = try next.apply(page, config: config, account: account.accountId)
            for draft in updates {
                try drafts.receive(draft)
            }
            try commit(next)
            if !page.hasMore {
                return
            }
        }
    }

    public func synchronizeWithBackoff() async throws {
        var delay: Duration = .seconds(1)
        let reported: [URLError.Code] = [.cancelled, .userAuthenticationRequired]
        while true {
            try Task.checkCancellation()
            do {
                try await synchronize()
                return
            } catch let error as URLError where !reported.contains(error.code) {
                try await Task.sleep(for: delay)
            } catch let InboxError.rejected(status, _) where status == 429 || status >= 500 {
                try await Task.sleep(for: delay)
            }
            delay *= 2
        }
    }
}

extension PendingSubmission {
    var isPermission: Bool {
        switch operation {
        case let .answer(value): if case .permission = value.answer {
                return true
            }
        case let .correct(value): if case .permission = value.submission.answer {
                return true
            }
        case .askBack: break
        }
        return false
    }
}
