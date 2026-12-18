#if canImport(Security)
    import Foundation
    import Security

    public struct KeychainCredentialStore: CredentialStore {
        public struct Failure: Error {
            public let status: OSStatus
        }

        private let root: URL
        private let pending: Bool

        public init(root: URL, pending: Bool = false) {
            self.pending = pending
            self.root = root
        }

        private var service: EnrollmentKeychain.Service {
            pending ? .pendingOwner : .owner
        }

        private func query(_ account: AccountId) -> [String: Any] {
            EnrollmentKeychain.query(service, account: account.stringValue)
        }

        public func token(for account: AccountId) throws -> String? {
            try EnrollmentKeychain.withLock { try lockedToken(for: account) }
        }

        private func lockedToken(for account: AccountId) throws -> String? {
            var search = query(account)
            search[kSecReturnData as String] = true
            var data: CFTypeRef?
            var status = SecItemCopyMatching(search as CFDictionary, &data)
            if status == errSecItemNotFound, let adopted = try EnrollmentKeychain.adopt(
                service, account: account.stringValue
            ) {
                data = adopted as NSData
                status = errSecSuccess
            }
            if status == errSecItemNotFound {
                #if DEBUG && (os(macOS) || targetEnvironment(simulator))
                    // Unsigned macOS reads report item-not-found even when writes lack entitlement.
                    status = SecItemUpdate(query(account) as CFDictionary, [:] as CFDictionary)
                    guard status == errSecMissingEntitlement else {
                        if status == errSecInteractionNotAllowed {
                            throw Failure(status: status)
                        }
                        return nil
                    }
                #else
                    return nil
                #endif
            }
            if let file = fallback(status, account) {
                do {
                    return try String(contentsOf: file, encoding: .utf8)
                } catch CocoaError.fileReadNoSuchFile { return nil }
            }
            guard status == errSecSuccess, let bytes = data as? Data else {
                throw Failure(status: status)
            }
            guard let token = String(data: bytes, encoding: .utf8) else {
                throw Failure(status: errSecDecode)
            }
            return token
        }

        public func setToken(_ token: String?, for account: AccountId) throws {
            try EnrollmentKeychain.withLock { try lockedSetToken(token, for: account) }
        }

        private func lockedSetToken(_ token: String?, for account: AccountId) throws {
            let search = query(account)
            let status: OSStatus
            if let token {
                let fields: [String: Any] = [
                    kSecValueData as String: Data(token.utf8),
                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                ]
                let updated = SecItemUpdate(search as CFDictionary, fields as CFDictionary)
                if updated == errSecItemNotFound {
                    let item = search.merging(fields) { _, new in new }
                    status = SecItemAdd(item as CFDictionary, nil)
                } else {
                    status = updated
                }
            } else {
                status = SecItemDelete(search as CFDictionary)
            }
            if [errSecSuccess, errSecItemNotFound].contains(status) {
                try EnrollmentKeychain.evict(service, account: account.stringValue)
            }
            if token == nil, status == errSecItemNotFound {
                return
            }
            if let file = fallback(status, account) {
                try storeDevelopmentToken(token, at: file)
            } else if status != errSecSuccess {
                throw Failure(status: status)
            }
        }

        private func fallback(_ status: OSStatus, _ account: AccountId) -> URL? {
            #if DEBUG && (os(macOS) || targetEnvironment(simulator))
                guard status == errSecMissingEntitlement else { return nil }
                #if targetEnvironment(simulator)
                    if EnrollmentKeychain.group != nil {
                        return nil
                    }
                #endif
                #if os(macOS)
                    var code: SecStaticCode?
                    var info: CFDictionary?
                    guard let executable = Bundle.main.executableURL,
                          SecStaticCodeCreateWithPath(executable as CFURL, [], &code) ==
                          errSecSuccess,
                          let code else { return nil }
                    let result = SecCodeCopySigningInformation(code, [], &info)
                    let flags = (info as? [String: Any])?[kSecCodeInfoFlags as String] as? UInt32
                    guard result == errSecCSUnsigned || flags
                        .map({ $0 & SecCodeSignatureFlags.adhoc.rawValue != 0 }) == true
                    else { return nil }
                #endif
                return AccountDirectory(root: root, accountId: account).directory
                    .appending(component: pending ? "pending-owner" : "development-token")
            #else
                return nil
            #endif
        }

        private func storeDevelopmentToken(_ token: String?, at file: URL) throws {
            let manager = FileManager.default
            guard let token else {
                if manager.fileExists(atPath: file.path) {
                    try manager.removeItem(at: file)
                }
                return
            }
            let folder = file.deletingLastPathComponent()
            try manager.createDirectory(at: folder, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            let temp = folder.appending(component: UUID().uuidString)
            guard manager.createFile(atPath: temp.path, contents: Data(token.utf8),
                                     attributes: [.posixPermissions: 0o600])
            else { throw CocoaError(.fileWriteUnknown) }
            defer { try? manager.removeItem(at: temp) }
            if manager.fileExists(atPath: file.path) {
                _ = try manager.replaceItemAt(
                    file,
                    withItemAt: temp,
                    options: .usingNewMetadataOnly
                )
            } else {
                try manager.moveItem(at: temp, to: file)
            }
        }
    }
#endif
