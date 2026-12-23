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
}

public enum NotificationPermission: Sendable {
    case undetermined, denied, authorized, provisional
}

public enum CloudAlertAvailability: Sendable {
    case notConfigured, unavailable, failed, available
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
    public let quietArtifactsMuted: Bool
    public let soundsEnabled: Bool
    public let tokenRefreshed: Bool

    public init(
        deviceId: DeviceId, platform: PushPlatform, environment: PushEnvironment,
        token: Data, quietArtifactsMuted: Bool = true, soundsEnabled: Bool = true,
        tokenRefreshed: Bool = false
    ) {
        self.deviceId = deviceId
        self.platform = platform
        self.environment = environment
        tokenHex = token.map { String(format: "%02x", $0) }.joined()
        pushEnabled = true
        self.quietArtifactsMuted = quietArtifactsMuted
        self.soundsEnabled = soundsEnabled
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
    public var platform = PushPlatform.ios
    public var permission = NotificationPermission.undetermined
    public var registration = PushRegistrationState.disabled
    public var quietArtifactsMuted = true
    public var soundsEnabled = true
    public var capability: PushStatus?
    public var cloudAlerts = CloudAlertAvailability.notConfigured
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
    private var serverSending: Bool {
        capability?.pushAvailable == true && capability?.providerStatus != .disabled
    }

    var canRetry: Bool {
        if registration == .removalPending {
            return true
        }
        guard permission != .denied else { return false }
        if registration == .unavailable {
            return true
        }
        guard registration == .registered else { return false }
        guard let capability else { return true }
        guard capability.pushAvailable, capability.providerStatus != .disabled else { return false }
        return capability.providerStatus != .configured || !capability.registered ||
            !capability.pushEnabled
    }

    var statusText: String {
        if permission == .denied {
            return platform == .ios ? "Blocked by iOS" : "Blocked by macOS"
        }
        switch registration {
        case .removalPending: return "Turning off…"
        case .missingEntitlement:
            return "Alerts need the App Store or TestFlight build."
        case .unavailable: return "Couldn’t register"
        case .disabled, .registering: return "Connecting to notifications…"
        case .registered: break
        }
        guard let capability else { return "Couldn’t register" }
        guard serverSending else {
            switch cloudAlerts {
            case .available: return "Alerts come from your Mac"
            case .unavailable: return "Sign in to iCloud to get alerts"
            case .failed: return "Couldn’t save to iCloud"
            case .notConfigured: return "This server isn’t sending alerts"
            }
        }
        if capability.providerStatus == .unregistered {
            return "Apple rejected this device token (HTTP 410)"
        }
        if capability.providerStatus == .failed {
            guard let code = capability.lastApnsStatus else {
                return "Couldn’t reach Apple push service"
            }
            return code >= 500 ? "Apple push service unavailable (HTTP \(code))"
                : "Apple rejected alerts (HTTP \(code))"
        }
        if canRetry {
            return "Couldn’t register"
        }
        if permission == .provisional {
            return "Delivered quietly"
        }
        return permission == .authorized ? "On" : "Connecting to notifications…"
    }
}

public extension NotificationController {
    internal static func key(account: AccountId?, device: DeviceId) -> String {
        "notifications.\(account?.stringValue ?? "").\(device.stringValue)"
    }

    internal func accepts(_ event: NotificationEvent) -> Bool {
        event.accountId == activeAccountId
    }

    func visitInbox() async {
        await reconnect()
    }
}
