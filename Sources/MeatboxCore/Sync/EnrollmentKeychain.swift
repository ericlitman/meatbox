import Foundation
import Security

public enum EnrollmentKeychain {
    public enum Service: String, CaseIterable, Sendable {
        case owner = "Meatbox"
        case pendingOwner = "Meatbox.PendingOwner"
        case remoteClaim = "Meatbox.RemoteClaim"
        case t3OAuth = "Meatbox T3 OAuth"

        public var accessible: CFString {
            self == .t3OAuth ? kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }

        fileprivate func legacies(_ account: String?) -> [[String: Any]] {
            var file: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: rawValue,
                kSecAttrSynchronizable as String: false,
            ]
            file[kSecAttrAccount as String] = account
            let protected = file.merging([kSecUseDataProtectionKeychain as String: true]) { $1 }
            #if os(macOS)
                return self == .t3OAuth ? [file, protected] : [protected]
            #else
                return [protected]
            #endif
        }
    }

    private static let lock = NSRecursiveLock()

    #if targetEnvironment(simulator)
        private static let isSimulator = true
    #else
        private static let isSimulator = false
    #endif

    static var group: String? {
        resolvedGroup(
            Bundle.main.object(forInfoDictionaryKey: "EnrollmentAccessGroup"),
            simulator: isSimulator
        )
    }

    static func resolvedGroup(_ raw: Any?, simulator: Bool) -> String? {
        guard !simulator, let group = raw as? String, group.hasSuffix(".com.meatbox.enrollment"),
              !group.contains("$") else { return nil }
        return group
    }

    public static func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    public static func query(_ service: Service, account: String) -> [String: Any] {
        let legacy = service.legacies(account)[0]
        guard let group else { return legacy }
        return legacy.merging([
            kSecAttrAccessGroup as String: group,
            kSecUseDataProtectionKeychain as String: true,
        ]) { $1 }
    }

    public static func adopt(_ service: Service, account: String) throws -> Data? {
        try withLock {
            var adopted: Data?
            for stray in try strays(service, account: account) {
                let data = try move(stray, service: service)
                adopted = adopted ?? data
            }
            return adopted
        }
    }

    public static func evict(_ service: Service, account: String) throws {
        try withLock {
            for stray in try strays(service, account: account) {
                try delete(stray)
            }
        }
    }

    public static func migrateAll() throws {
        try withLock {
            for service in Service.allCases {
                for stray in try strays(service, account: nil) {
                    _ = try move(stray, service: service)
                }
            }
        }
    }

    private static func strays(_ service: Service, account: String?) throws -> [[String: Any]] {
        guard let group else { return [] }
        return try service.legacies(account).flatMap { legacy in
            var search = legacy
            search[kSecReturnAttributes as String] = true
            search[kSecMatchLimit as String] = kSecMatchLimitAll
            var result: CFTypeRef?
            let status = SecItemCopyMatching(search as CFDictionary, &result)
            if status == errSecItemNotFound {
                return [[String: Any]]()
            }
            guard status == errSecSuccess, let items = result as? [[String: Any]]
            else { throw PairingProblem.save }
            let protected = legacy[kSecUseDataProtectionKeychain as String] as? Bool == true
            return try items.compactMap { item in
                guard let account = item[kSecAttrAccount as String] as? String
                else { throw PairingProblem.save }
                let other = item[kSecAttrAccessGroup as String] as? String
                guard other != group else { return nil }
                var stray = legacy
                stray[kSecAttrAccount as String] = account
                if protected {
                    guard let other else { throw PairingProblem.save }
                    stray[kSecAttrAccessGroup as String] = other
                }
                return stray
            }
        }
    }

    private static func move(_ stray: [String: Any], service: Service) throws -> Data {
        guard let account = stray[kSecAttrAccount as String] as? String
        else { throw PairingProblem.save }
        var search = stray
        search[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(search as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { throw PairingProblem.save }
        var item = query(service, account: account)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = service.accessible
        guard [errSecSuccess, errSecDuplicateItem].contains(SecItemAdd(item as CFDictionary, nil))
        else { throw PairingProblem.save }
        try delete(stray)
        return data
    }

    private static func delete(_ stray: [String: Any]) throws {
        guard [errSecSuccess, errSecItemNotFound].contains(SecItemDelete(stray as CFDictionary))
        else { throw PairingProblem.save }
    }
}
