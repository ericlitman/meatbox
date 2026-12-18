import Foundation
import Security

struct SyncedEnrollment: Codable, Sendable {
    let account: ServerAccount
    let credentialId: String
    let token: String
    let migrationSeq: UInt64
}

public enum SyncedEnrollmentStore {
    private static var query: [String: Any]? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "EnrollmentAccessGroup")
            as? String, group.hasSuffix(".com.meatbox.enrollment"),
            !group.contains("$") else { return nil }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Meatbox.SyncedEnrollment",
            kSecAttrAccessGroup as String: group,
            kSecAttrSynchronizable as String: true,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    static func records() throws -> [SyncedEnrollment] {
        guard var search = query else { return [] }
        search[kSecReturnData as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        if [errSecItemNotFound, errSecMissingEntitlement, errSecNotAvailable].contains(status) {
            return []
        }
        guard status == errSecSuccess, let values = result as? [Data] else {
            throw KeychainCredentialStore.Failure(status: status)
        }
        return try values.map { try JSONDecoder().decode(SyncedEnrollment.self, from: $0) }
            .filter { !dismissed($0.account.id) }
            .sorted { $0.migrationSeq > $1.migrationSeq }
            .reduce(into: []) { result, record in
                if !result.contains(where: { $0.account.id == record.account.id }) {
                    result.append(record)
                }
            }
    }

    @discardableResult
    static func export(_ record: SyncedEnrollment) throws -> Bool {
        guard var search = query else { return false }
        let saved = try records().filter { $0.account.id == record.account.id }
        guard saved.allSatisfy({ $0.account.key == record.account.key &&
                $0.migrationSeq <= record.migrationSeq }) else { return false }
        let id = record.account.id.stringValue
        search[kSecAttrAccount as String] = "\(id).\(record.migrationSeq)"
        let fields: [String: Any] = try [
            kSecValueData as String: JSONEncoder().encode(record),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        var status = SecItemUpdate(search as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(search.merging(fields) { _, new in new } as CFDictionary, nil)
        }
        if [errSecMissingEntitlement, errSecNotAvailable].contains(status) {
            return false
        }
        guard status == errSecSuccess else { throw KeychainCredentialStore.Failure(status: status) }
        return true
    }

    public static func dismiss(_ id: AccountId, removed: Bool = true) {
        UserDefaults.standard.set(removed, forKey: "removed.\(id.stringValue)")
    }

    static func dismissed(_ id: AccountId) -> Bool {
        UserDefaults.standard.bool(forKey: "removed.\(id.stringValue)")
    }
}
