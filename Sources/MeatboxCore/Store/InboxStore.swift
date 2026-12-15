#if canImport(Observation)
    import Foundation
    import Observation

    @MainActor @Observable
    public final class InboxStore {
        public private(set) var cache = InboxCache()
        public private(set) var lastRefresh: Date?
        public private(set) var freshness = SyncFreshness.unavailable
        public private(set) var unsynced: Set<RequestId> = []
        public var filter = InboxFilter()
        public private(set) var editOwners: [RequestId: UUID] = [:]
        public let engine: SyncEngine
        private var active = true

        public init(engine: SyncEngine) {
            self.engine = engine
        }

        public var projection: InboxProjection {
            InboxOrdering.project(cache, freshness: freshness, filter: filter, unsynced: unsynced)
        }

        public func request(for row: PendingDecisionSummary) throws -> DecisionRequest {
            guard row.accountId == engine.drafts.account.accountId,
                  let request = cache.requests[row.id],
                  request.revision.revision == row.expectedRevision
            else { throw InboxError.invalidAction("stale revision") }
            return request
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
            if record.unsynced {
                unsynced.insert(base.requestId)
            } else {
                unsynced.remove(base.requestId)
            }
            return record.draft
        }

        public func reload() async throws {
            let (latest, status) = try await engine.current()
            guard active else { throw CancellationError() }
            cache = latest
            freshness = status
            unsynced = try Set(cache.requests.values.compactMap { request in
                let id = request.identity.requestId
                let record = try engine.drafts.load(id, revision: request.revision.revision)
                return record?.unsynced == true ? id : nil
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

        public func refresh() async throws {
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
            cache = InboxCache()
            freshness = .unavailable
            unsynced.removeAll()
            editOwners.removeAll()
            filter = InboxFilter()
        }
    }

    @MainActor @Observable
    public final class AccountSessionManager {
        public private(set) var inbox: InboxStore?
        public private(set) var transport: HTTPInboxTransport?
        private let root: URL
        private let credentials: any CredentialStore
        private let replaced: any CredentialStore

        public init(
            root: URL, credentials: any CredentialStore, replaced: any CredentialStore
        ) {
            self.root = root
            self.credentials = credentials
            self.replaced = replaced
        }

        public func activate(_ id: AccountId, endpoint: URL, key: String) async throws {
            try close()
            let account = AccountDirectory(root: root, accountId: id)
            let client = try HTTPInboxTransport(endpoint: endpoint, account: account,
                                                publicKeyEd25519: key, credentials: credentials)
            let store = try InboxStore(engine: SyncEngine(account: account, transport: client))
            transport = client
            inbox = store
            try await store.reload()
            if (try? replaced.token(for: id)) != nil {
                Task { await retireReplaced(id, endpoint: endpoint, key: key) }
            }
        }

        public func authorize(
            _ token: String, for id: AccountId, at endpoint: URL, key: String
        ) async throws {
            let account = AccountDirectory(root: root, accountId: id)
            let previous = try account.access { try credentials.token(for: id) }
            try HTTPInboxTransport.authorize(token, at: endpoint, key: key, account: account,
                                             credentials: credentials)
            guard let previous, previous != token else { return }
            let held = InMemoryCredentialStore()
            held.setToken(previous, for: id)
            if await !retirePush(id, endpoint: endpoint, key: key, credentials: held) {
                try? replaced.setToken(previous, for: id)
            }
        }

        public func retireReplaced(_ id: AccountId, endpoint: URL, key: String) async {
            if await retirePush(id, endpoint: endpoint, key: key, credentials: replaced) {
                try? replaced.setToken(nil, for: id)
            }
        }

        private func retirePush(
            _ id: AccountId, endpoint: URL, key: String, credentials store: any CredentialStore
        ) async -> Bool {
            guard (try? store.token(for: id)) != nil,
                  let client = try? HTTPInboxTransport(
                      endpoint: endpoint, account: AccountDirectory(root: root, accountId: id),
                      publicKeyEd25519: key, credentials: store
                  ) else { return false }
            let settled: Bool
            do {
                try await client.deletePush()
                settled = true
            } catch let InboxError.rejected(status, _) {
                settled = status < 500 && status != 408 && status != 429
            } catch {
                settled = error as? InboxError == .wrongAccount
            }
            await client.stop()
            return settled
        }

        public func verify(_ offer: PairingOffer, saved: URL, key: String) async throws {
            guard offer.publicKeyEd25519 == key,
                  try await recognizes(
                      offer.publicUrl,
                      for: offer.accountId,
                      saved: saved,
                      key: key
                  )
            else { throw PairingProblem.changed }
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

        public func revoke(_ id: AccountId) throws {
            if inbox?.engine.drafts.account.accountId == id {
                try close()
            }
            try credentials.setToken(nil, for: id)
            try replaced.setToken(nil, for: id)
            let account = AccountDirectory(root: root, accountId: id)
            try account.invalidate {
                if FileManager.default.fileExists(atPath: account.directory.path) {
                    try FileManager.default.removeItem(at: account.directory)
                }
            }
        }
    }
#endif
