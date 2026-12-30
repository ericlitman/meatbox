import Foundation

public enum AppGroupStorageError: LocalizedError {
    case containerUnavailable(String)
    case containerUnwritable(String, String)
    case migrationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .containerUnavailable:
            "Meatbox can’t open its shared storage. Check the app’s signing configuration."
        case let .containerUnwritable(_, reason):
            "Meatbox can’t write to shared storage. \(reason)"
        case let .migrationFailed(reason):
            "Meatbox couldn’t transfer the inbox to shared storage. \(reason)"
        }
    }
}

public struct AppGroupStorage: Sendable {
    public let root: URL
    private let locks: URL
    private let shared: Bool

    public var isPublished: Bool {
        FileManager.default.fileExists(atPath: root.appending(path: "accounts.json").path)
    }

    private var silentAlerts: URL {
        root.appending(path: "silent-alerts")
    }

    public var alertsAreSilent: Bool {
        FileManager.default.fileExists(atPath: silentAlerts.path)
    }

    public func silenceAlerts(_ silent: Bool) throws {
        if silent {
            try Data().write(to: silentAlerts)
        } else if alertsAreSilent {
            try FileManager.default.removeItem(at: silentAlerts)
        }
    }

    public static func declaredIdentifier(from raw: Any?) -> String? {
        guard let value = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              value.hasPrefix("group."), !value.contains("$") else { return nil }
        return value
    }

    public static func resolve(
        declaredGroup: String?, containerURL: (String) -> URL?,
        legacyRoot: URL, allowMigration: Bool, legacyDefaults: UserDefaults? = nil
    ) throws -> Self {
        let storage: Self
        if let group = declaredGroup {
            guard let container = containerURL(group) else {
                throw AppGroupStorageError.containerUnavailable(group)
            }
            let base = container.appending(path: "Meatbox")
            storage = Self(root: base.appending(path: "store-v1"),
                           locks: base.appending(path: "locks"), shared: true)
            do {
                try SharedFileLock.withLock(at: storage.locks.appending(path: "storage.lock")) {}
            } catch let error as SharedFileLockError {
                throw error
            } catch {
                throw AppGroupStorageError.containerUnwritable(group, error.localizedDescription)
            }
        } else {
            storage = Self(root: legacyRoot, locks: legacyRoot.appending(path: "locks"),
                           shared: false)
        }
        if allowMigration {
            try storage.migrateIfNeeded(
                from: legacyRoot,
                legacyDefaults: legacyDefaults ?? .standard
            )
        }
        return storage
    }

    private func migrateIfNeeded(from legacyRoot: URL, legacyDefaults: UserDefaults) throws {
        let manager = FileManager.default
        let base = root.deletingLastPathComponent()
        let legacyList = legacyRoot.appending(path: "accounts.json")
        let accounts = legacyRoot.appending(path: "accounts")
        do {
            try SharedFileLock.withLock(at: locks.appending(path: "storage.lock")) {
                if shared ? manager.fileExists(atPath: root.path) : isPublished {
                    return
                }
                let data = try manager.fileExists(atPath: legacyList.path)
                    ? Data(contentsOf: legacyList) : legacyDefaults.data(forKey: "accounts")
                let list = try data.map { try JSONDecoder().decode([ServerAccount].self, from: $0) }
                    ?? []
                if shared {
                    let children = try manager.contentsOfDirectory(at: base,
                                                                   includingPropertiesForKeys: nil)
                    for item in children where item.lastPathComponent.hasPrefix("staging-") {
                        try manager.removeItem(at: item)
                    }
                    let stage = base.appending(path: "staging-\(UUID())")
                    try manager.createDirectory(at: stage, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
                    try SharedFileLock.protect(stage)
                    if manager.fileExists(atPath: accounts.path) {
                        let copy = stage.appending(path: "accounts")
                        try manager.copyItem(at: accounts, to: copy)
                        try Self.protectTree(copy)
                    }
                    try JSONEncoder().encode(list).write(to: stage.appending(path: "accounts.json"),
                                                         options: .meatboxAtomic)
                    try manager.moveItem(at: stage, to: root)
                    if manager.fileExists(atPath: accounts.path) {
                        try manager.removeItem(at: accounts)
                    }
                    if manager.fileExists(atPath: legacyList.path) {
                        try manager.removeItem(at: legacyList)
                    }
                } else {
                    try saveAccounts(list)
                }
                legacyDefaults.removeObject(forKey: "accounts")
            }
        } catch let error as SharedFileLockError {
            throw error
        } catch {
            throw AppGroupStorageError.migrationFailed(error.localizedDescription)
        }
    }

    private static func protectTree(_ url: URL) throws {
        let manager = FileManager.default
        let type = try manager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        guard type != .typeSymbolicLink else { return }
        try SharedFileLock.protect(url)
        if type == .typeDirectory {
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            for child in try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                try protectTree(child)
            }
        } else if ["development-token", "pending-owner"].contains(url.lastPathComponent) {
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    public func loadAccounts() throws -> [ServerAccount] {
        try SharedFileLock.withLock(at: locks.appending(path: "accounts.lock")) {
            let data = try Data(contentsOf: root.appending(path: "accounts.json"))
            return try JSONDecoder().decode([ServerAccount].self, from: data)
        }
    }

    public func saveAccounts(_ accounts: [ServerAccount]) throws {
        try SharedFileLock.withLock(at: locks.appending(path: "accounts.lock")) {
            try JSONEncoder().encode(accounts).write(to: root.appending(path: "accounts.json"),
                                                     options: .meatboxAtomic)
        }
    }

    private var cloudAccounts: URL {
        root.appending(path: "cloud-accounts.json")
    }

    public func loadCloudAccounts() throws -> [ServerAccount] {
        do {
            return try JSONDecoder().decode([ServerAccount].self,
                                            from: Data(contentsOf: cloudAccounts))
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    public func saveCloudAccounts(_ accounts: [ServerAccount]) throws {
        try JSONEncoder().encode(accounts).write(to: cloudAccounts, options: .meatboxAtomic)
    }
}
