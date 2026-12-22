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
    private var failure: SyncFailure?
    private var syncing = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public func ensureConversation(for requestId: RequestId) async throws -> URL {
        try await transport.ensureConversation(for: requestId)
    }

    public init(account: AccountDirectory, transport: any InboxTransport) throws {
        try self.init(account: account, transport: transport, draftUploadDelay: .seconds(1))
    }

    init(
        account: AccountDirectory, transport: any InboxTransport, draftUploadDelay: Duration,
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
        let saved = try account.access { try account.load(InboxCache.self, at: url) }
        var loaded = saved ?? InboxCache()
        guard loaded.requests.values.allSatisfy({ $0.authority.recipientId == account.accountId })
        else { throw InboxError.wrongAccount }
        let settled = store.settle(loaded.pendingAskBackSettlements)
        loaded.pendingAskBackSettlements.removeAll(where: settled.contains)
        var changed = !settled.isEmpty
        var rescoped = false
        if let expected = transport.tokenHash, loaded.tokenHash != expected {
            loaded.rescope(to: expected)
            changed = true
            rescoped = true
        }
        if changed {
            try account.access {
                if rescoped {
                    do {
                        try FileManager.default.removeItem(at: account.summariesFile)
                    } catch CocoaError.fileNoSuchFile {}
                }
                try account.write(loaded, to: url)
            }
        }
        cache = loaded
        freshness = loaded.cursor == nil ? .unavailable : .stale
    }

    public func current() throws -> (InboxCache, SyncFreshness) {
        try account.access { (cache, freshness) }
    }

    private func commit(now: Date = Date(), _ change: (inout InboxCache) throws -> Void) throws {
        try account.access {
            var next = try account.load(InboxCache.self, at: file) ?? cache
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
    public func synchronize() async throws {
        while syncing {
            await withCheckedContinuation { waiters.append($0) }
        }
        try account.access {}
        syncing = true
        defer { release() }
        do {
            try settleAskBacks()
            if cache.cursor == nil {
                try await bootstrap()
            }
            repeat {
                var replayed: Set<RequestId> = []
                while let pending = cache.journal.first {
                    try Task.checkCancellation()
                    try await replay(pending)
                    replayed.insert(pending.requestId)
                }
                try await pull()
                if let draftSync {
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
            } while !cache.journal.isEmpty
            try account.access {}
            failure = nil
            freshness = .live
            let active = Set(InboxOrdering.project(cache, freshness: .live)[.toAnswer].map(\.id))
            account.pruneSummaries(keeping: active)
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

    private func bootstrap() async throws {
        try account.access {}
        let snapshot = try await transport.snapshot()
        try Task.checkCancellation()
        var next = cache
        try next.reset(snapshot, account: account.accountId)
        for draft in snapshot.drafts {
            try drafts.receive(draft)
        }
        try commit { $0.adoptServerState(of: next) }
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
            try commit { $0.adoptServerState(of: next) }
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

extension PendingSubmission {
    var answer: AnswerPayload? {
        switch operation {
        case let .answer(value): value.answer
        case let .correct(value): value.submission.answer
        case .askBack: nil
        }
    }

    var screenshots: [ContentDigest] {
        guard case let .buildCheck(check)? = answer else { return [] }
        return check.checks.flatMap(\.attachmentIds).compactMap {
            try? ContentDigest($0.stringValue)
        }
    }

    var isPermission: Bool {
        if case .permission = answer {
            return true
        }
        return false
    }
}
