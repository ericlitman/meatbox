import Foundation

public extension Identifier where Brand == DeviceBrand {
    static func installed(_ preferences: UserDefaults = .standard) throws -> Self {
        let key = "notifications.deviceId"
        let saved = preferences.string(forKey: key) ?? UUID().uuidString
        preferences.set(saved, forKey: key)
        return try Self(saved)
    }
}
