#if canImport(Observation)
    import Foundation
    import Observation

    @MainActor @Observable
    public final class InboxStore {
        public private(set) var cache = InboxCache()
        public private(set) var lastRefresh: Date?
        private var activeRefresh: Task<Void, Error>?
        public private(set) var failure: SyncFailure?
        public private(set) var freshness = SyncFreshness.unavailable
        public private(set) var draftNotices: [RequestId: DraftNotice] = [:]
        public private(set) var draftRevisions: [RequestId: UInt64] = [:]
        private var failedDrafts: Set<DraftKey> = []
        private var lastSyncSeq: [DraftKey: UInt64] = [:]
        public var filter = InboxFilter()
        public private(set) var editOwners: [RequestId: UUID] = [:]
        public let engine: SyncEngine
        public let persistSummaries: Bool
        public private(set) var savedSummaries: [String: CachedSummary]
        private var active = true
        private var deadlineTask: Task<Void, Never>?

        private func scheduleDeadline() {
            deadlineTask?.cancel()
            guard let deadline = cache.nextInboxDeadline else { return }
            deadlineTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(deadline.timeIntervalSinceNow))
                guard !Task.isCancelled, let self, active else { return }
                withMutation(keyPath: \.projection) {}
                scheduleDeadline()
            }
        }

        public init(engine: SyncEngine, persistSummaries: Bool = true) {
            self.engine = engine
            self.persistSummaries = persistSummaries
            savedSummaries = persistSummaries ? engine.drafts.account.loadSummaries() : [:]
            engine.drafts.observe(self)
            Task { [weak self] in
                await engine.draftSync?.setUpdateHandler { [weak self] update in
                    Task { @MainActor in self?.draftSynced(update) }
                }
            }
        }

        public var projection: InboxProjection {
            access(keyPath: \.projection)
            return InboxOrdering.project(cache, freshness: freshness, filter: filter,
                                         draftNotices: draftNotices)
        }

        public var unfilteredProjection: InboxProjection {
            access(keyPath: \.projection)
            return InboxOrdering.project(cache, freshness: freshness, draftNotices: draftNotices)
        }

        public var canUndoClearRecentHistory: Bool {
            cache.canUndoClearRecentHistory
        }

        public func recentAnswered(now: Date = Date()) -> RecentAnsweredHistory {
            access(keyPath: \.projection)
            let rows = InboxOrdering.project(cache, freshness: freshness, filter: filter,
                                             now: now, draftNotices: draftNotices)
            return InboxOrdering.recentAnswered(rows, cache: cache, now: now)
        }

        public func clearRecentHistory(_ rows: [PendingDecisionSummary]) async throws {
            guard active else { throw CancellationError() }
            try await InboxActionController(engine: engine).clearRecentHistory(rows)
            try await reload()
        }

        public func undoClearRecentHistory() async throws {
            guard active else { throw CancellationError() }
            try await InboxActionController(engine: engine).undoClearRecentHistory()
            try await reload()
        }

        public func request(for row: PendingDecisionSummary) throws -> DecisionRequest {
            let request = try currentRequest(for: row)
            guard request.revision.revision == row.expectedRevision
            else { throw InboxError.invalidAction("stale revision") }
            return request
        }

        public func shownRequest(
            for row: PendingDecisionSummary, in requests: [RequestId: DecisionRequest]
        ) -> DecisionRequest? {
            guard let request = requests[row.id], eligible(request, for: row),
                  request.revision.revision == row.expectedRevision else { return nil }
            return request
        }

        public func currentRequest(for row: PendingDecisionSummary) throws -> DecisionRequest {
            guard let request = cache.requests[row.id], eligible(request, for: row),
                  request.revision.revision >= row.expectedRevision
            else { throw InboxError.invalidAction("Request unavailable") }
            return request
        }

        private func eligible(_ request: DecisionRequest, for row: PendingDecisionSummary) -> Bool {
            active && row.accountId == engine.drafts.account.accountId &&
                request.identity == row.identity &&
                request.authority.recipientId == row.accountId &&
                request.revision.state != .staged
        }

        public func editHere(_ id: RequestId, surface: UUID) {
            guard active else { return }
            editOwners[id] = surface
        }

        public func release(_ id: RequestId, surface: UUID) {
            if editOwners[id] == surface {
                editOwners[id] = nil
            }
        }

        public func edit(_ draft: DraftDocument, viewport: DraftViewport, surface: UUID) throws {
            try edit(draft, viewport: viewport, surface: surface) { $0 = draft }
        }

        @discardableResult
        public func edit(
            _ base: DraftDocument,
            viewport: DraftViewport,
            surface: UUID,
            change: (inout DraftDocument) throws -> Void
        ) throws -> DraftDocument {
            guard editOwners[base.requestId] == surface else {
                throw InboxError.invalidAction("read only")
            }
            return try engine.drafts.edit(base, viewport: viewport, change: change).draft
        }

        public func reloadFromDisk() async throws {
            try await engine.reloadFromDisk()
            try await reload()
        }

        public func reload() async throws {
            let state = try await engine.inboxState()
            let snapshot = await engine.draftSync?.failureSnapshot()
            guard active else { throw CancellationError() }
            cache = state.cache
            savedSummaries = persistSummaries ? engine.drafts.account.loadSummaries() : [:]
            scheduleDeadline()
            freshness = state.freshness
            failure = state.failure
            if let snapshot {
                for key in failedDrafts.union(snapshot.failed) {
                    guard lastSyncSeq[key, default: 0] <= snapshot.seq else { continue }
                    setFailure(snapshot.failed.contains(key), for: key)
                }
            }
            var notices: [RequestId: DraftNotice] = [:]
            for (id, request) in cache.requests where !request.revision.state.isTerminal {
                let key = DraftKey(requestId: id, revision: request.revision.revision)
                notices[id] = try notice(key)
            }
            draftNotices = notices
        }

        public func perform(
            _ action: (InboxActionController) async throws -> Void,
            committed: () -> Void = {}
        ) async throws {
            guard active else { throw CancellationError() }
            do {
                try await action(InboxActionController(engine: engine))
            } catch {
                try await reload()
                throw error
            }
            try await reload()
            committed()
            if !cache.journal.isEmpty {
                try await refresh()
            }
        }

        public var refreshing: Bool {
            activeRefresh != nil
        }

        public func ensureConversation(for requestId: RequestId) async throws -> URL {
            guard active else { throw CancellationError() }
            let url = try await InboxActionController(engine: engine)
                .ensureConversation(for: requestId)
            guard active else { throw CancellationError() }
            Task { try? await self.refresh() }
            return url
        }

        public func refresh(for event: NotificationEvent? = nil) async throws {
            guard active else { throw CancellationError() }
            if let task = activeRefresh {
                let result = await task.result
                guard active else { throw CancellationError() }
                if let event, !needsCatchUp(for: event, after: result) {
                    return try result.get()
                }
            }
            try await startOrJoinRefresh()
        }

        private func needsCatchUp(
            for event: NotificationEvent, after result: Result<Void, Error>
        ) -> Bool {
            guard event.accountId == engine.drafts.account.accountId else { return false }
            if case .failure = result {
                return true
            }
            return freshness != .live || !cache.coversCursorAndVersion(of: event)
        }

        private func startOrJoinRefresh() async throws {
            guard active else { throw CancellationError() }
            if let activeRefresh {
                return try await activeRefresh.value
            }
            let task = Task { @MainActor in
                defer { activeRefresh = nil }
                do {
                    try await engine.synchronize()
                } catch {
                    try await reload()
                    throw error
                }
                try await reload()
                lastRefresh = Date()
            }
            activeRefresh = task
            try await task.value
        }

        public func close() throws {
            engine.drafts.close()
            active = false
            activeRefresh?.cancel()
            activeRefresh = nil
            deadlineTask?.cancel()
            cache = InboxCache()
            freshness = .unavailable
            failure = nil
            Task { [engine] in await engine.draftSync?.cancelAll() }
            draftNotices.removeAll()
            draftRevisions.removeAll()
            failedDrafts.removeAll()
            lastSyncSeq.removeAll()
            editOwners.removeAll()
            filter = InboxFilter()
        }
    }

    extension InboxStore {
        public func draftNotice(for id: RequestId) -> DraftNotice? {
            draftNotices[id]
        }

        private func notice(_ key: DraftKey) throws -> DraftNotice? {
            switch try engine.drafts.localState(key.requestId, revision: key.revision) {
            case .none: nil
            case .unsynced: freshness != .live || failedDrafts.contains(key) ? .unsynced : nil
            case .attachmentsOnly: .attachmentsOnly
            }
        }

        func draftEdited(_ key: DraftKey) {
            guard let request = cache.requests[key.requestId], !request.revision.state.isTerminal,
                  request.revision.revision == key.revision else { return }
            let next = try? notice(key)
            if draftNotices[key.requestId] != next {
                draftNotices[key.requestId] = next
            }
        }

        private func setFailure(_ failed: Bool, for key: DraftKey) {
            if failed {
                failedDrafts.insert(key)
            } else {
                failedDrafts.remove(key)
            }
        }

        private func draftSynced(_ update: DraftSyncUpdate) {
            let key = update.key
            guard active, update.seq > lastSyncSeq[key, default: 0] else { return }
            lastSyncSeq[key] = update.seq
            setFailure(update.failed, for: key)
            guard cache.requests[key.requestId]?.revision.revision == key.revision else { return }
            if update.synced {
                draftRevisions[key.requestId, default: 0] &+= 1
            }
            draftEdited(key)
        }

        public func flushDraft(_ id: RequestId, revision: UInt32) {
            Task { [engine] in await engine.draftSync?.flushPending(id, revision: revision) }
        }

        public func flushPendingDrafts() {
            Task { [engine] in await engine.draftSync?.flushAllPending() }
        }
    }

    @MainActor @Observable
    public final class AccountSessionManager {
        public private(set) var inbox: InboxStore?
        public private(set) var transport: HTTPInboxTransport?
        public private(set) var activeTransport: (any InboxTransport)?
        private let root: URL
        private let credentials: any CredentialStore

        public init(root: URL, credentials: any CredentialStore) {
            self.root = root
            self.credentials = credentials
        }

        public func activate(
            _ id: AccountId, endpoint: URL, key: String,
            forgetRelayed: (@Sendable (IdempotencyKey) async throws -> Void)? = nil
        ) async throws {
            try close()
            let client = try HTTPInboxTransport(endpoint: endpoint,
                                                account: AccountDirectory(root: root,
                                                                          accountId: id),
                                                publicKeyEd25519: key, credentials: credentials)
            try await activate(id, transport: client, forgetRelayed: forgetRelayed)
        }

        public func activate(
            _ id: AccountId, transport client: any InboxTransport,
            forgetRelayed: (@Sendable (IdempotencyKey) async throws -> Void)? = nil
        ) async throws {
            try close()
            let account = AccountDirectory(root: root, accountId: id)
            let store = try InboxStore(engine: SyncEngine(account: account, transport: client,
                                                          forgetRelayed: forgetRelayed))
            transport = client as? HTTPInboxTransport
            activeTransport = client
            inbox = store
            try await store.reload()
        }

        public func authorize(
            _ token: String, for id: AccountId, at endpoint: URL, key: String
        ) throws {
            try HTTPInboxTransport.authorize(token, at: endpoint, key: key,
                                             account: AccountDirectory(root: root, accountId: id),
                                             credentials: credentials)
        }

        public func recognizes(
            _ endpoint: URL, for id: AccountId, saved: URL, key: String
        ) async throws -> Bool {
            let client = try HTTPInboxTransport(endpoint: saved,
                                                account: AccountDirectory(
                                                    root: root,
                                                    accountId: id
                                                ),
                                                publicKeyEd25519: key, credentials: credentials)
            let current = await client.endpoint
            await client.stop()
            return try [saved, current].map(EndpointMigration.normalized)
                .contains(EndpointMigration.normalized(endpoint))
        }

        public func close() throws {
            try inbox?.close()
            inbox = nil
            if let transport {
                Task { await transport.stop() }
            }
            transport = nil
            activeTransport = nil
        }

        public func revoke(_ id: AccountId) throws {
            if inbox?.engine.drafts.account.accountId == id {
                try close()
            }
            try credentials.setToken(nil, for: id)
            let account = AccountDirectory(root: root, accountId: id)
            try account.invalidate {
                if FileManager.default.fileExists(atPath: account.directory.path) {
                    try FileManager.default.removeItem(at: account.directory)
                }
            }
        }
    }
#endif
