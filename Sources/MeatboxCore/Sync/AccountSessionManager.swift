import CryptoKit
import Foundation
import os

extension SHA256.Digest {
    var hex: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

public struct CachedSummary: Codable, Sendable {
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
    let key: String
    private static let liveness = OSAllocatedUnfairLock(
        initialState: [String: OSAllocatedUnfairLock<Bool>]()
    )

    public init(root: URL, accountId: AccountId) {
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

    public func loadSummaries() -> [Data: String] {
        guard let entries = try? access({
            try load([String: CachedSummary].self, at: summariesFile)
        }) else { return [:] }
        var result: [Data: String] = [:]
        for entry in entries.values {
            guard !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            result[entry.key] = entry.text
        }
        return result
    }

    public func saveSummary(_ entry: CachedSummary, for id: RequestId) {
        try? access {
            var entries = (try? load([String: CachedSummary].self, at: summariesFile)) ?? [:]
            entries[id.stringValue] = entry
            try write(entries, to: summariesFile)
        }
    }

    func pruneSummaries(keeping activeIds: Set<RequestId>) {
        try? access {
            guard let existing = try? load([String: CachedSummary].self, at: summariesFile),
                  !existing.isEmpty else { return }
            let keep = Set(activeIds.map(\.stringValue))
            let next = existing.filter { keep.contains($0.key) }
            if next.count < existing.count {
                try write(next, to: summariesFile)
            }
        }
    }

    func access<T>(_ operation: () throws -> T) throws -> T {
        try active.withLockUnchecked { live in
            guard live else { throw CancellationError() }
            return try operation()
        }
    }

    func invalidate(after flush: () throws -> Void) rethrows {
        try active.withLockUnchecked { live in
            try flush()
            if live {
                Self.liveness.withLock { $0[key] = nil }
            }
            live = false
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
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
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
