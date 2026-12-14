#if canImport(Observation)
    import Foundation
    import Observation

    @MainActor @Observable
    public final class InboxStore {
        public private(set) var cache = InboxCache()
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

    public struct PreparedPairing: Sendable {
        public let accountId: AccountId
        let token: String
        let tokenHash: String
        let expectedLiveEndpoint: Data?
        let verifiedEndpoint: Data?
        let verifiedSnapshot: SyncSnapshot
    }

    @MainActor @Observable
    public final class AccountSessionManager {
        public private(set) var inbox: InboxStore?
        public private(set) var transport: HTTPInboxTransport?
        private let root: URL
        private let credentials: any CredentialStore

        public init(root: URL, credentials: any CredentialStore) {
            self.root = root
            self.credentials = credentials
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
        }

        public func recognizes(
            _ endpoint: URL, for id: AccountId, saved: URL, key: String
        ) throws -> Bool {
            let account = AccountDirectory(root: root, accountId: id)
            let migrated = try HTTPInboxTransport.migratedEndpoint(account, publicKeyEd25519: key)
            let known = try [saved, migrated].compactMap(\.self).map(EndpointMigration.normalized)
            return try known.contains(EndpointMigration.normalized(endpoint))
        }

        public func stored(_ id: AccountId) -> Bool {
            let account = AccountDirectory(root: root, accountId: id)
            return FileManager.default.fileExists(atPath: account.directory.path)
        }

        public func prepare(
            _ id: AccountId, endpoint: URL, key: String, token: String
        ) async throws -> PreparedPairing {
            let scratch = FileManager.default.temporaryDirectory
                .appending(component: UUID().uuidString)
            let account = AccountDirectory(root: scratch, accountId: id)
            defer {
                account.invalidate {}
                try? FileManager.default.removeItem(at: scratch)
            }
            let expected = try contents(of: "endpoint.json", in: AccountDirectory(root: root,
                                                                                  accountId: id))
            if let expected {
                try FileManager.default.createDirectory(at: account.directory,
                                                        withIntermediateDirectories: true)
                try expected.write(to: account.directory.appending(component: "endpoint.json"))
            }
            let credentials = InMemoryCredentialStore()
            credentials.setToken(token, for: id)
            let probe = try HTTPInboxTransport(endpoint: endpoint, account: account,
                                               publicKeyEd25519: key, credentials: credentials)
            let snapshot: SyncSnapshot
            do {
                _ = try await probe.sessionInfo()
                snapshot = try await probe.snapshot()
            } catch {
                await probe.stop()
                throw error
            }
            await probe.stop()
            var verified = InboxCache()
            try verified.reset(snapshot, account: id)
            guard let hash = probe.tokenHash,
                  snapshot.drafts.allSatisfy({ $0.draft.accountId == id })
            else { throw InboxError.wrongAccount }
            return try PreparedPairing(accountId: id, token: token, tokenHash: hash,
                                       expectedLiveEndpoint: expected,
                                       verifiedEndpoint: contents(of: "endpoint.json",
                                                                  in: account),
                                       verifiedSnapshot: snapshot)
        }

        public func commit(
            _ prepared: PreparedPairing, endpoint: URL, key: String,
            adopting adopt: () throws -> Void
        ) async throws {
            try close()
            let id = prepared.accountId
            let live = AccountDirectory(root: root, accountId: id)
            guard try contents(of: "endpoint.json", in: live) == prepared.expectedLiveEndpoint
            else { throw InboxError.invalidAction("endpoint moved") }
            let token = try credentials.token(for: id)
            let cached = try contents(of: "inbox.json", in: live)
            do {
                try restore(prepared.verifiedEndpoint, as: "endpoint.json", in: live)
                try install(prepared.verifiedSnapshot, hash: prepared.tokenHash, in: live)
                try credentials.setToken(prepared.token, for: id)
                try await activate(id, endpoint: endpoint, key: key)
                try adopt()
            } catch {
                try? close()
                try? credentials.setToken(token, for: id)
                let restored = AccountDirectory(root: root, accountId: id)
                try? restore(cached, as: "inbox.json", in: restored)
                try? restore(prepared.expectedLiveEndpoint, as: "endpoint.json", in: restored)
                throw error
            }
        }

        private func install(
            _ snapshot: SyncSnapshot, hash: String, in account: AccountDirectory
        ) throws {
            let file = account.directory.appending(component: "inbox.json")
            var next = try account.access { try account.load(InboxCache.self, at: file) }
                ?? InboxCache()
            next.rescope(to: hash)
            try next.reset(snapshot, account: account.accountId)
            let drafts = DraftFileStore(account: account)
            for draft in snapshot.drafts {
                try drafts.receive(draft)
            }
            try account.access { try account.write(next, to: file) }
        }

        private func contents(of name: String, in account: AccountDirectory) throws -> Data? {
            try account.access {
                do {
                    return try Data(contentsOf: account.directory.appending(component: name))
                } catch CocoaError.fileReadNoSuchFile {
                    return nil
                }
            }
        }

        private func restore(_ data: Data?, as name: String, in account: AccountDirectory) throws {
            let file = account.directory.appending(component: name)
            try account.access {
                if let data {
                    try data.write(to: file, options: .atomic)
                } else if FileManager.default.fileExists(atPath: file.path) {
                    try FileManager.default.removeItem(at: file)
                }
            }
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
            let account = AccountDirectory(root: root, accountId: id)
            try account.invalidate {
                if FileManager.default.fileExists(atPath: account.directory.path) {
                    try FileManager.default.removeItem(at: account.directory)
                }
            }
        }
    }
#endif
