import CryptoKit
import Foundation
import os

extension SHA256.Digest {
    var hex: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

public final class AccountDirectory: Sendable {
    public let accountId: AccountId
    public let directory: URL
    private let active: OSAllocatedUnfairLock<Bool>
    private let livenessKey: String
    private static let liveness = OSAllocatedUnfairLock(
        initialState: [String: OSAllocatedUnfairLock<Bool>]()
    )

    public init(root: URL, accountId: AccountId) {
        self.accountId = accountId
        directory = root.appending(path: "accounts").appending(component: Self.slug(accountId))
        let key = Self.canonicalPath(directory)
        livenessKey = key
        active = Self.liveness.withLock { locks in
            if let shared = locks[key] {
                return shared
            }
            let created = OSAllocatedUnfairLock(initialState: true)
            locks[key] = created
            return created
        }
    }

    private static func canonicalPath(_ url: URL) -> String {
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
                Self.liveness.withLock { $0[livenessKey] = nil }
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
