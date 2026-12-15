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
    public var platform = PushPlatform.ios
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
    var delivering: Bool {
        enabled && registration == .registered
            && (permission == .authorized || permission == .provisional)
            && serverSending && !canRetry
    }

    private var serverSending: Bool {
        capability?.pushAvailable == true && capability?.providerStatus != .disabled
    }

    var canRetry: Bool {
        if registration == .removalPending {
            return true
        }
        guard enabled, permission != .denied else { return false }
        if registration == .unavailable {
            return true
        }
        guard registration == .registered else { return false }
        guard let capability else { return true }
        guard capability.pushAvailable, capability.providerStatus != .disabled else { return false }
        return capability.providerStatus != .configured || !capability.registered ||
            !capability.pushEnabled
    }

    var statusText: String? {
        if enabled, permission == .denied {
            return platform == .ios ? "Blocked by iOS" : "Blocked by macOS"
        }
        if registration == .removalPending {
            return "Turning off…"
        }
        guard enabled else { return nil }
        switch registration {
        case .missingEntitlement:
            return "Preference saved. Alerts need the App Store or TestFlight build."
        case .unavailable: return "Couldn’t register"
        case .disabled, .registering, .removalPending: return "Connecting to notifications…"
        case .registered: break
        }
        if canRetry {
            return "Couldn’t register"
        }
        guard serverSending else { return "This server isn’t sending alerts" }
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

    static func preference(
        account: AccountId?, device: DeviceId, defaults: UserDefaults = .standard
    ) -> Bool {
        defaults.object(forKey: key(account: account, device: device)) as? Bool ?? true
    }

    static func recordPairing(
        account: AccountId, device: DeviceId, enabled: Bool, defaults: UserDefaults = .standard
    ) {
        defaults.set(enabled, forKey: key(account: account, device: device))
        if !enabled {
            PushRemovalRegistry(preferences: defaults, deviceId: device).insert(account)
        }
    }

    internal func accepts(_ event: NotificationEvent) -> Bool {
        state.enabled && event.accountId == activeAccountId
    }

    var needsFirstVisit: Bool {
        activeAccountId != nil && preferences.object(forKey: preferenceKey) == nil
    }

    func visitInbox() async {
        if needsFirstVisit || preferences.bool(forKey: preferenceKey + ".pending") {
            await setEnabled(true)
        } else {
            await reconnect()
        }
    }
}
