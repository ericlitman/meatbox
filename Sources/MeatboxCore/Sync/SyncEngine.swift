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
    private(set) var freshness: SyncFreshness
    private var failure: SyncFailure?
    private var syncing = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public func ensureConversation(for requestId: RequestId) async throws -> URL {
        try await transport.ensureConversation(for: requestId)
    }

    public init(
        account: AccountDirectory, transport: any InboxTransport, settleOutgoing: Bool = true
    ) throws {
        try self.init(account: account, transport: transport, settleOutgoing: settleOutgoing,
                      draftUploadDelay: .seconds(1))
    }

    init(
        account: AccountDirectory, transport: any InboxTransport, settleOutgoing: Bool = true,
        draftUploadDelay: Duration,
        sleep: @escaping @Sendable (Duration) async throws
            -> Void = { try await Task.sleep(for: $0) }
    ) throws {
        guard transport.accountId == account.accountId else { throw InboxError.wrongAccount }
        self.account = account
        self.transport = transport
        let store = DraftFileStore(account: account)
        drafts = store
        draftSync = (transport as? any DraftTransport).map {
            DraftSyncCoordinator(store: store, transport: $0, delay: draftUploadDelay, sleep: sleep)
        }
        let url = account.directory.appending(component: "inbox.json")
        file = url
        let loaded = try account.coordinated {
            var loaded = try account.loadInbox(at: url) ?? InboxCache()
            let settled = settleOutgoing ? store
                .settleUnlocked(loaded.pendingAskBackSettlements) : []
            loaded.pendingAskBackSettlements.removeAll(where: settled.contains)
            let original = loaded.tokenHash
            if let expected = transport.tokenHash, original != expected {
                loaded.rescope(to: expected)
                do {
                    try FileManager.default.removeItem(at: account.summariesFile)
                } catch CocoaError.fileNoSuchFile {}
            }
            if original != loaded.tokenHash || !settled.isEmpty {
                try account.write(loaded, to: url)
            }
            return loaded
        }
        cache = loaded
        freshness = loaded.cursor == nil ? .unavailable : .stale
    }

    public func current() throws -> (InboxCache, SyncFreshness) {
        try account.access { (cache, freshness) }
    }

    func diskCache() throws -> InboxCache? {
        guard let saved = try account.loadInbox(at: file) else { return nil }
        guard saved.tokenHash == cache.tokenHash,
              transport.tokenHash == nil || transport.tokenHash == saved.tokenHash
        else { throw InboxError.wrongAccount }
        return saved
    }

    public func reloadFromDisk() throws {
        guard let saved = try account.coordinated({ try diskCache() }) else { return }
        if saved.cursor == nil {
            freshness = .unavailable
        } else if saved.cursor != cache.cursor || freshness != .live {
            freshness = .stale
        }
        cache = saved
    }

    private func commit(now: Date = Date(), _ change: (inout InboxCache) throws -> Void) throws {
        try account.coordinated {
            var next = try diskCache() ?? cache
            try change(&next)
            next.pruneHistory(now: now)
            try account.write(next, to: file)
            cache = next
        }
    }

    private func settleAskBacks() throws {
        let settled = drafts.settle(cache.pendingAskBackSettlements)
        guard !settled.isEmpty else { return }
        try commit { $0.pendingAskBackSettlements.removeAll(where: settled.contains) }
    }

    private func release() {
        syncing = false
        for waiter in waiters {
            waiter.resume()
        }
        waiters.removeAll()
    }

    public func clearRecentHistory(
        _ identities: [SettledReceiptIdentity], now: Date = Date()
    ) throws {
        try commit(now: now) { $0.clearRecentHistory(identities, now: now) }
    }

    public func undoClearRecentHistory() throws {
        try commit { $0.undoClearRecentHistory() }
    }

    public func mute(_ project: ProjectId, muted: Bool) throws {
        try commit { next in
            if muted {
                next.muted.insert(project)
            } else {
                next.muted.remove(project)
            }
        }
    }

    public func snooze(_ id: RequestId, until: Date?) throws {
        try commit { $0.snoozed[id] = until }
    }

    public func pruneReplyFiles(_ digests: Set<ContentDigest>, for id: RequestId) {
        let queued = cache.journal.filter { $0.requestId == id }
            .flatMap { $0.answer?.replyAttachments ?? [] }
        drafts.pruneReplyFiles(digests, for: id, keeping: Set(queued.map(\.digest)))
    }

    func enqueue(_ pending: PendingSubmission, request: DecisionRequest) throws {
        guard !pending.isPermission else { throw InboxError.invalidAction("live confirmation") }
        try commit { next in
            guard next.requests[pending.requestId] == request, pending.requestId.isPathSegment,
                  request.authority.recipientId == account.accountId,
                  !next.journal.contains(where: { $0.requestId == pending.requestId })
            else { throw InboxError.invalidAction("stale or pending") }
            next.journal.append(pending)
            next.conflicts[pending.requestId] = nil
        }
    }

    func confirm(_ pending: PendingSubmission, request: DecisionRequest) async throws {
        while syncing {
            await withCheckedContinuation { waiters.append($0) }
        }
        guard pending.isPermission, freshness == .live
        else { throw InboxError.invalidAction("live confirmation") }
        syncing = true
        defer { release() }
        try commit { next in
            guard next.requests[pending.requestId] == request, next.journal.isEmpty
            else { throw InboxError.invalidAction("live confirmation") }
            next.journal.append(pending)
        }
        do {
            if let rejection = try await submit(pending) {
                throw rejection
            }
        } catch {
            await failed(error)
            throw error
        }
    }
}

extension SyncEngine {
    private func submit(_ pending: PendingSubmission) async throws -> (any Error)? {
        try account.access {}
        do {
            let project = cache.requests[pending.requestId]?.identity.projectId
            if let http = transport as? HTTPInboxTransport, let project {
                for file in pending.answer?.replyAttachments ?? [] {
                    try await http.uploadReply(file, requestId: pending.requestId,
                                               project: project, from: drafts)
                }
            }
            let receipt = try await transport.submit(pending)
            try Task.checkCancellation()
            try commit { next in
                try next.accept(receipt, for: pending)
                if case let .askBack(question, anchors, _) = pending.operation {
                    next.pendingAskBackSettlements.append(
                        AskBackSettlement(question: question, anchors: anchors)
                    )
                }
            }
            if case let .answered(record) = receipt.outcome {
                drafts.promote(record.submission.answer.replyAttachments, for: pending.requestId)
                let sent = record.submission.answer.replyAttachments.map(\.digest)
                try? drafts.clearReplyAttachments(pending.requestId,
                                                  revision: record.submission.baseRevision,
                                                  removing: Set(sent))
            }
            try? settleAskBacks()
            return nil
        } catch {
            guard let (code, winner) = Self.permanentRejection(error) else { throw error }
            try commit { $0.reject(pending, code: code, winner: winner) }
            return error
        }
    }

    static func permanentRejection(_ error: any Error) -> (String, TerminalOutcome?)? {
        switch error {
        case let InboxError.conflict(code, _, winner): (code, winner)
        case let InboxError.rejected(status, code)
            where (400 ..< 500).contains(status) && ![401, 408, 429].contains(status):
            (code, nil)
        case URLError.badURL: ("invalid_request", nil)
        default: nil
        }
    }
}

extension SyncEngine {
    public func pullOnly() async throws {
        try await synchronize(outgoing: false)
    }

    public func synchronize() async throws {
        try await synchronize(outgoing: true)
    }

    private func synchronize(outgoing: Bool) async throws {
        while syncing {
            await withCheckedContinuation { waiters.append($0) }
        }
        syncing = true
        defer { release() }
        do {
            try reloadFromDisk()
            if outgoing {
                try settleAskBacks()
            }
            if cache.cursor == nil {
                try await bootstrap()
            }
            repeat {
                var replayed: Set<RequestId> = []
                while outgoing, let pending = cache.journal.first {
                    try Task.checkCancellation()
                    try await replay(pending)
                    replayed.insert(pending.requestId)
                }
                try await pull()
                if outgoing, let draftSync {
                    for (id, request) in cache.requests {
                        try Task.checkCancellation()
                        do {
                            let revision = request.revision.revision
                            if replayed.contains(id) || request.revision.state != .open {
                                try await draftSync.sync(id, revision: revision)
                            } else {
                                try await draftSync.syncIfSettled(id, revision: revision)
                            }
                        } catch let error as CancellationError {
                            throw error
                        } catch {
                            try Task.checkCancellation()
                        }
                    }
                }
            } while outgoing && !cache.journal.isEmpty
            try account.coordinated {
                cache = try diskCache() ?? cache
                let rows = InboxOrdering.project(cache, freshness: .live)[.toAnswer]
                try? account.pruneSummariesUnlocked(keeping: Set(rows.map(\.id)))
            }
            failure = nil
            freshness = .live
        } catch {
            await failed(error)
            throw error
        }
    }

    private func replay(_ pending: PendingSubmission) async throws {
        if pending.isPermission {
            try commit { $0.reject(pending, code: "confirmation_required", winner: nil) }
        } else if cache.unsupported[pending.requestId.stringValue] != nil {
            try commit { $0.reject(pending, code: "unsupported_schema", winner: nil) }
        } else {
            try await restage(pending)
            _ = try await submit(pending)
        }
    }

    private func bootstrap(force: Bool = false) async throws {
        let base = cache
        let token = cache.tokenHash
        let snapshot = try await transport.snapshot()
        try Task.checkCancellation()
        try commit { disk in
            guard disk.tokenHash == token else { throw CancellationError() }
            guard disk.cursor == nil || (disk.cursor ?? 0) < snapshot.cursor ||
                (force && disk.cursor == base.cursor && disk.requests == base.requests)
            else { return }
            try disk.reset(snapshot, account: account.accountId)
            for draft in snapshot.drafts {
                try drafts.receiveUnlocked(draft)
            }
        }
    }

    private func pull() async throws {
        try reloadFromDisk()
        if cache.cursor == nil {
            try await bootstrap()
        }
        while let cursor = cache.cursor {
            try Task.checkCancellation()
            let token = cache.tokenHash
            let page: SyncPage
            do {
                page = try await transport.changes(cursor: cursor)
            } catch InboxError.cursorExpired {
                try await bootstrap(force: true)
                continue
            }
            guard page.cursor >= cursor, !page.hasMore || page.cursor > cursor
            else { throw InboxError.invalidCursor }
            try Task.checkCancellation()
            let config = try await page.configVersion > (cache.configVersion ?? 0)
                ? transport.config(etag: nil)?.config : nil
            try Task.checkCancellation()
            try commit { disk in
                guard disk.tokenHash == token else { throw CancellationError() }
                guard let current = disk.cursor, current < page.cursor ||
                    (current == page.cursor && !page.hasMore) else { return }
                let newer = config
                    .flatMap { $0.configVersion > (disk.configVersion ?? 0) ? $0 : nil }
                let updates = try disk.apply(page, config: newer, account: account.accountId)
                for draft in updates {
                    try drafts.receiveUnlocked(draft)
                }
            }
            if !page.hasMore {
                return
            }
        }
    }

    public func synchronizeWithBackoff() async throws {
        var delay: Duration = .seconds(1)
        let reported: [URLError.Code] = [
            .cancelled, .userAuthenticationRequired, .serverCertificateUntrusted,
            .serverCertificateHasBadDate, .serverCertificateNotYetValid,
            .serverCertificateHasUnknownRoot, .secureConnectionFailed,
            .clientCertificateRejected, .clientCertificateRequired,
        ]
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

extension SyncEngine {
    struct InboxState: Sendable {
        let cache: InboxCache
        let freshness: SyncFreshness
        let failure: SyncFailure?
    }

    func inboxState() throws -> InboxState {
        try account.access { InboxState(cache: cache, freshness: freshness, failure: failure) }
    }

    private func failed(_ error: any Error) async {
        let endpoint = await (transport as? HTTPInboxTransport)?.endpoint
        failure = SyncFailure(error, endpoint: endpoint)
        freshness = cache.cursor == nil ? .unavailable : .stale
    }

    private func restage(_ pending: PendingSubmission) async throws {
        guard let uploads = transport as? any ScreenshotTransport,
              let project = cache.requests[pending.requestId]?.identity.projectId else { return }
        for digest in pending.screenshots where (try? drafts.screenshot(digest)) != nil {
            do {
                _ = try await uploads.uploadScreenshot(digest, project: project, from: drafts)
            } catch {
                switch error {
                case InboxError.rejected(408, _), InboxError.rejected(429, _),
                     InboxError.rejected(500..., _):
                    throw error
                case let failure as URLError where ![.badServerResponse, .badURL]
                    .contains(failure.code):
                    throw error
                default: break
                }
            }
        }
    }
}
