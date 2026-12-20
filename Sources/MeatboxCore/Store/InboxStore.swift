#if canImport(Observation)
    import Foundation
    import Observation

    @MainActor @Observable
    public final class InboxStore {
        public private(set) var cache = InboxCache()
        public private(set) var lastRefresh: Date?
        private var activeRefreshes = 0
        public private(set) var failure: SyncFailure?
        public private(set) var freshness = SyncFreshness.unavailable
        public private(set) var unsynced: Set<RequestId> = []
        public var filter = InboxFilter()
        public private(set) var editOwners: [RequestId: UUID] = [:]
        public let engine: SyncEngine
        public let persistSummaries: Bool
        public let savedSummaries: [String: CachedSummary]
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
        }

        public var projection: InboxProjection {
            access(keyPath: \.projection)
            return InboxOrdering.project(cache, freshness: freshness, filter: filter,
                                         unsynced: unsynced)
        }

        public var canUndoClearRecentHistory: Bool {
            cache.canUndoClearRecentHistory
        }

        public func recentAnswered(now: Date = Date()) -> RecentAnsweredHistory {
            access(keyPath: \.projection)
            let rows = InboxOrdering.project(cache, freshness: freshness, filter: filter,
                                             now: now, unsynced: unsynced)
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
            let record = try engine.drafts.edit(base, viewport: viewport, change: change)
            if try engine.drafts.holdsLocalState(base.requestId, revision: base.baseRevision) {
                unsynced.insert(base.requestId)
            } else {
                unsynced.remove(base.requestId)
            }
            return record.draft
        }

        public func reload() async throws {
            let state = try await engine.inboxState()
            guard active else { throw CancellationError() }
            cache = state.cache
            scheduleDeadline()
            freshness = state.freshness
            failure = state.failure
            unsynced = try Set(cache.requests.values.compactMap { request in
                let id = request.identity.requestId
                return try engine.drafts.holdsLocalState(id, revision: request.revision.revision)
                    ? id : nil
            })
        }

        public func perform(_ action: (InboxActionController) async throws -> Void) async throws {
            guard active else { throw CancellationError() }
            do {
                try await action(InboxActionController(engine: engine))
            } catch {
                try await reload()
                throw error
            }
            try await reload()
            if !cache.journal.isEmpty {
                try await refresh()
            }
        }

        public var refreshing: Bool {
            activeRefreshes > 0
        }

        public func refresh() async throws {
            activeRefreshes += 1
            defer { activeRefreshes -= 1 }
            do {
                try await engine.synchronize()
            } catch {
                try await reload()
                throw error
            }
            try await reload()
            lastRefresh = Date()
        }

        func close() throws {
            engine.drafts.close()
            active = false
            deadlineTask?.cancel()
            cache = InboxCache()
            freshness = .unavailable
            failure = nil
            unsynced.removeAll()
            editOwners.removeAll()
            filter = InboxFilter()
        }
    }

    @MainActor @Observable
    public final class AccountSessionManager {
        public private(set) var inbox: InboxStore?
        public private(set) var transport: HTTPInboxTransport?
        public private(set) var retired: [ServerAccount]
        private let root: URL
        private let credentials: any CredentialStore
        private let preferences: UserDefaults

        public init(
            root: URL, credentials: any CredentialStore, preferences: UserDefaults = .standard
        ) {
            self.root = root
            self.credentials = credentials
            self.preferences = preferences
            retired = preferences.data(forKey: "retiredAccounts").flatMap {
                try? JSONDecoder().decode([ServerAccount].self, from: $0)
            } ?? []
        }

        public func activate(_ id: AccountId, endpoint: URL, key: String) async throws {
            try close()
            try keepRetired(retired.filter { $0.id != id })
            let account = AccountDirectory(root: root, accountId: id)
            let client = try HTTPInboxTransport(endpoint: endpoint, account: account,
                                                publicKeyEd25519: key, credentials: credentials)
            let store = try InboxStore(engine: SyncEngine(account: account, transport: client))
            transport = client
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
        }

        public func retire(_ account: ServerAccount, device: DeviceId) throws {
            PushRemovalRegistry(preferences: preferences, deviceId: device).insert(account.id)
            try keepRetired(retired.filter { $0.id != account.id } + [account])
        }

        public func forget(_ id: AccountId) throws {
            guard retired.contains(where: { $0.id == id }) else { return }
            try revoke(id)
            try keepRetired(retired.filter { $0.id != id })
        }

        private func keepRetired(_ accounts: [ServerAccount]) throws {
            try preferences.set(JSONEncoder().encode(accounts), forKey: "retiredAccounts")
            retired = accounts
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
