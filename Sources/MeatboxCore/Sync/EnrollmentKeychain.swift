import Foundation
import Security

public enum EnrollmentKeychain {
    static var group: String? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "EnrollmentAccessGroup")
            as? String, group.hasSuffix(".com.meatbox.enrollment"),
            !group.contains("$") else { return nil }
        return group
    }

    public static func scoped(_ legacy: [String: Any]) -> [String: Any] {
        guard let group else { return legacy }
        return legacy.merging([
            kSecAttrAccessGroup as String: group,
            kSecUseDataProtectionKeychain as String: true,
        ]) { _, new in new }
    }

    public static func adopt(_ legacy: [String: Any], accessible: CFString) -> Data? {
        guard group != nil else { return nil }
        var search = legacy
        search[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(search as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        var item = scoped(legacy)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = accessible
        guard [errSecSuccess, errSecDuplicateItem].contains(SecItemAdd(item as CFDictionary, nil))
        else { return nil }
        evict(legacy)
        return data
    }

    public static func evict(_ legacy: [String: Any]) {
        guard let group else { return }
        guard legacy[kSecUseDataProtectionKeychain as String] as? Bool == true else {
            SecItemDelete(legacy as CFDictionary)
            return
        }
        var search = legacy
        search[kSecReturnAttributes as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        guard SecItemCopyMatching(search as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return }
        let strays = items.compactMap { $0[kSecAttrAccessGroup as String] as? String }
        for other in strays where other != group {
            let stray = legacy.merging([kSecAttrAccessGroup as String: other]) { _, new in new }
            SecItemDelete(stray as CFDictionary)
        }
    }
}
