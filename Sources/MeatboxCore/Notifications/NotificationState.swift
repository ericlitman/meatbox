import Foundation

public enum PushPlatform: String, Codable, Sendable {
    case ios, macos
}

public enum PushEnvironment: String, Codable, Sendable {
    case sandbox, production

    public init?(apsEnvironment: String) {
        switch apsEnvironment {
        case "development": self = .sandbox
        case "production": self = .production
        default: return nil
        }
    }

    public init?(provisioningProfile profile: Data) {
        guard let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8),
                                      in: start.lowerBound ..< profile.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: profile[start.lowerBound ..< end.upperBound], format: nil
              ) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let value = entitlements["aps-environment"] as? String
        else { return nil }
        self.init(apsEnvironment: value)
    }
}

public enum NotificationPreview: String, Codable, Sendable {
    case generic, hidden
}

public enum NotificationPermission: Sendable {
    case undetermined, denied, authorized, provisional
}

public enum PushRegistrationState: Sendable, Equatable {
    case disabled, registering, registered, unavailable, missingEntitlement, removalPending
}

public struct PushRegistration: Encodable, Sendable {
    public let deviceId: DeviceId
    public let platform: PushPlatform
    public let environment: PushEnvironment
    public let tokenHex: String
    public let pushEnabled: Bool
    public let previewMode: NotificationPreview
    public let quietArtifactsMuted: Bool
    public let tokenRefreshed: Bool

    public init(
        deviceId: DeviceId, platform: PushPlatform, environment: PushEnvironment,
        token: Data, previewMode: NotificationPreview = .generic,
        quietArtifactsMuted: Bool = true, tokenRefreshed: Bool = false
    ) {
        self.deviceId = deviceId
        self.platform = platform
        self.environment = environment
        tokenHex = token.map { String(format: "%02x", $0) }.joined()
        pushEnabled = true
        self.previewMode = previewMode
        self.quietArtifactsMuted = quietArtifactsMuted
        self.tokenRefreshed = tokenRefreshed
    }
}

public struct PushStatus: Decodable, Sendable {
    public enum Provider: String, Decodable, Sendable {
        case disabled, configured, failed, unregistered
    }

    public let pushAvailable: Bool
    public let providerStatus: Provider
    public let registered: Bool
    public let pushEnabled: Bool
    public let lastApnsAcceptedAt: Timestamp?
    public let lastApnsStatus: Int?
}

public struct ActiveReview: Sendable {
    public let requestId: RequestId
    public let expiresAt: Date

    public init(requestId: RequestId, expiresAt: Date) {
        self.requestId = requestId
        self.expiresAt = expiresAt
    }
}

public struct NotificationState: Sendable {
    public var enabled = false
    public var permission = NotificationPermission.undetermined
    public var registration = PushRegistrationState.disabled
    public var previewMode = NotificationPreview.generic
    public var quietArtifactsMuted = true
    public var capability: PushStatus?
    public var review: ActiveReview?
    public var clientObservedAt: Date?
    public var serverAcceptedAt: Date? {
        capability?.lastApnsAcceptedAt?.date
    }

    public init() {}
}

public struct NotificationEvent: Codable, Hashable, Sendable {
    public let accountId: AccountId
    public let requestId: RequestId
    public let revision: UInt32
    public let eventSeq: UInt64
    public let updatedAt: Timestamp

    public init(request: DecisionRequest, eventSeq: UInt64) {
        accountId = request.authority.recipientId
        requestId = request.identity.requestId
        revision = request.revision.revision
        updatedAt = request.revision.updatedAt
        self.eventSeq = eventSeq
    }

    public init?(change: SyncChange) {
        guard case let .supported(request)? = change.request,
              [.open, .reference].contains(request.revision.state)
        else { return nil }
        self.init(request: request, eventSeq: change.seq)
    }

    public init?(userInfo: [AnyHashable: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: userInfo),
              let event = try? JSONDecoder().decode(Self.self, from: data)
        else { return nil }
        self = event
    }
}

public extension NotificationState {
    var statusText: String? {
        if registration == .removalPending {
            return "Waiting to turn off push on the server"
        }
        guard enabled else { return nil }
        if permission == .denied {
            return "Notifications are off in system settings"
        }
        if registration == .missingEntitlement {
            return "This build doesn’t support push"
        }
        if registration == .unavailable {
            return "Device registration failed"
        }
        switch capability?.providerStatus {
        case .disabled: return "This server has no APNs key"
        case .failed: return "The last push failed"
        case .unregistered: return "APNs no longer recognizes this device"
        case nil: return "Server status unavailable"
        case .configured: return registration == .registering ? "Registering device" : nil
        }
    }
}
