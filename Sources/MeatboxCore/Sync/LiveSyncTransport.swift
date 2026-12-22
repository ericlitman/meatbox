public struct LiveSyncSessionState: Decodable, Sendable {
    public let sessionId: String
    public let startSeq: UInt64
    public let ackedSeq: UInt64
    public let leaseExpiresAtMs: Int64
    public let leaseActive: Bool
    public let pushActive: Bool
    public let grantedThroughSeq: UInt64
}

public struct LiveSyncPollResult: Decodable, Sendable {
    public let leaseActive: Bool
    public let pushActive: Bool
    public let changed: Bool
    public let publications: [NotificationEvent]
}

public enum LiveSyncOutcome<Value: Sendable>: Sendable {
    case value(Value)
    case unsupported
}

public protocol LiveSyncTransport: Sendable {
    func openLiveSync(leaseSeconds: Int) async throws -> LiveSyncOutcome<LiveSyncSessionState>
    func updateLiveSync(
        sessionId: String, ackSeq: UInt64?, leaseSeconds: Int
    ) async throws -> LiveSyncOutcome<LiveSyncSessionState>
    func pollLiveSync(
        sessionId: String, cursor: UInt64, afterSeq: UInt64, configVersion: UInt64?,
        waitSeconds: Int
    ) async throws -> LiveSyncOutcome<LiveSyncPollResult>
    func releaseLiveSync(sessionId: String) async
}
