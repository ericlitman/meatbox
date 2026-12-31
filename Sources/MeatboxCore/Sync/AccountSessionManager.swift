import CryptoKit
import Foundation
import os

extension SHA256.Digest {
    var hex: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

public struct CachedSummary: Codable, Equatable, Sendable {
    public let key: Data
    public let text: String

    public init(key: Data, text: String) {
        self.key = key
        self.text = text
    }
}

public final class AccountDirectory: Sendable {
    public let accountId: AccountId
    public let directory: URL
    private let active: OSAllocatedUnfairLock<Bool>
    let lockFile: URL
    private let commitGuard: (@Sendable () throws -> Bool)?
    let key: String
    private static let liveness = OSAllocatedUnfairLock(
        initialState: [String: OSAllocatedUnfairLock<Bool>]()
    )

    public init(
        root: URL, accountId: AccountId, commitGuard: (@Sendable () throws -> Bool)? = nil
    ) {
        self.commitGuard = commitGuard
        lockFile = root.appending(path: "locks/\(Self.slug(accountId)).lock")
        self.accountId = accountId
        directory = root.appending(path: "accounts").appending(component: Self.slug(accountId))
        let key = Self.canonicalPath(directory)
        self.key = key
        active = Self.liveness.withLock { locks in
            if let shared = locks[key] {
                return shared
            }
            let created = OSAllocatedUnfairLock(initialState: true)
            locks[key] = created
            return created
        }
    }

    static func canonicalPath(_ url: URL) -> String {
        var existing = url.standardizedFileURL
        var missing: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            missing.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        let path = missing.reduce(existing.resolvingSymlinksInPath()) {
            $0.appending(component: $1)
        }.path.precomposedStringWithCanonicalMapping
        let values = try? existing.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        return values?.volumeSupportsCaseSensitiveNames == true
            ? path : path.folding(options: .caseInsensitive, locale: nil)
    }

    static func slug(_ id: some ContractString) -> String {
        SHA256.hash(data: Data(id.stringValue.utf8)).hex
    }

    public func blob(_ digest: ContentDigest) -> URL {
        directory.appending(path: "blobs")
            .appending(component: String(digest.stringValue.suffix(64)))
    }

    func endpointFile(for token: String) -> URL {
        directory.appending(path: "endpoints")
            .appending(component: SHA256.hash(data: Data(token.utf8)).hex + ".json")
    }

    func draft(_ id: RequestId, revision: UInt32) -> URL {
        directory.appending(path: "drafts/\(Self.slug(id))/\(revision)/draft.json")
    }

    func drafts(_ id: RequestId) -> URL {
        directory.appending(path: "drafts").appending(component: Self.slug(id))
    }

    var summariesFile: URL {
        directory.appending(component: "summaries.json")
    }

    public func loadSummaries() -> [String: CachedSummary] {
        (try? coordinated { loadSummariesUnlocked() }) ?? [:]
    }

    private func loadSummariesUnlocked() -> [String: CachedSummary] {
        let entries = (try? load([String: CachedSummary].self, at: summariesFile)) ?? [:]
        return entries.filter {
            !$0.value.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    func saveSummary(_ entry: CachedSummary, for id: RequestId) {
        try? coordinated { try saveSummaryUnlocked(entry, for: id) }
    }

    func saveSummaryUnlocked(_ entry: CachedSummary, for id: RequestId) throws {
        var entries = loadSummariesUnlocked()
        guard entries[id.stringValue] != entry else { return }
        entries[id.stringValue] = entry
        try write(entries, to: summariesFile)
    }

    func pruneSummaries(keeping activeIds: Set<RequestId>) {
        try? coordinated { try pruneSummariesUnlocked(keeping: activeIds) }
    }

    func pruneSummariesUnlocked(keeping activeIds: Set<RequestId>) throws {
        let existing = loadSummariesUnlocked()
        let keep = Set(activeIds.map(\.stringValue))
        let next = existing.filter { keep.contains($0.key) }
        if next.count < existing.count {
            try write(next, to: summariesFile)
        }
    }

    func coordinated<T>(_ operation: () throws -> T) throws -> T {
        try SharedFileLock.withLock(at: lockFile) {
            try access {
                guard try commitGuard?() != false else { throw CancellationError() }
                return try operation()
            }
        }
    }

    func verifyLive() throws {
        let live = active.withLock { $0 }
        guard live else { throw CancellationError() }
        guard try commitGuard?() != false else { throw CancellationError() }
    }

    func readUnlocked<T>(_ operation: () throws -> T) throws -> T {
        try verifyLive()
        let result: T
        do {
            result = try operation()
        } catch {
            try verifyLive()
            throw error
        }
        try verifyLive()
        return result
    }

    func access<T>(_ operation: () throws -> T) throws -> T {
        try active.withLockUnchecked { live in
            guard live else { throw CancellationError() }
            return try operation()
        }
    }

    func deactivate(_ cleanup: () -> Void = {}) {
        active.withLockUnchecked { live in
            cleanup()
            if live {
                Self.liveness.withLock { $0[key] = nil }
            }
            live = false
        }
    }

    func invalidate(after flush: () throws -> Void) throws {
        try SharedFileLock.withLock(at: lockFile) {
            try active.withLockUnchecked { live in
                try flush()
                if live {
                    Self.liveness.withLock { $0[key] = nil }
                }
                live = false
            }
        }
    }

    func load<T: Decodable>(_ type: T.Type, at url: URL) throws -> T? {
        do {
            return try JSONDecoder().decode(type, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    func write(_ value: some Encodable, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: url, options: .meatboxAtomic)
    }
}

public protocol CredentialStore: Sendable {
    func token(for account: AccountId) throws -> String?
    func setToken(_ token: String?, for account: AccountId) throws
}

public final class InMemoryCredentialStore: CredentialStore {
    private let tokens = OSAllocatedUnfairLock(initialState: [AccountId: String]())

    public init() {}

    public func token(for account: AccountId) -> String? {
        tokens.withLock { $0[account] }
    }

    public func setToken(_ token: String?, for account: AccountId) {
        tokens.withLock { $0[account] = token }
    }
}

extension AccountDirectory {
    func loadInbox(at url: URL) throws -> InboxCache? {
        let saved = try load(InboxCache.self, at: url)
        guard saved?.requests.values.allSatisfy({ $0.authority.recipientId == accountId }) != false
        else { throw InboxError.wrongAccount }
        return saved
    }
}

#if canImport(Observation)
    import Observation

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
            let files = try (client as? HTTPInboxTransport).map {
                try AttachmentStore(transport: $0, byteLimit: .max)
            }
            let store = try InboxStore(engine: SyncEngine(account: account, transport: client,
                                                          forgetRelayed: forgetRelayed),
                                       attachments: files)
            transport = client as? HTTPInboxTransport
            activeTransport = client
            inbox = store
            try await store.reload()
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
