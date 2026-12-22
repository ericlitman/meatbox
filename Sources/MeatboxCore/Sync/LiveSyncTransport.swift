public struct LivePublication: Decodable, Sendable {
    enum Owner: String, Decodable {
        case app, apns
    }

    let event: NotificationEvent
    let owner: Owner
    let remainingMs: Int64?

    private enum CodingKeys: CodingKey {
        case owner, remainingMs
    }

    public init(from decoder: Decoder) throws {
        event = try NotificationEvent(from: decoder)
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        owner = try fields.decode(Owner.self, forKey: .owner)
        remainingMs = try fields.decodeIfPresent(Int64.self, forKey: .remainingMs)
    }
}

public protocol LiveSyncTransport: Sendable {
    func waitForPublications(
        connectionId: String, cursor: UInt64, seenSeq: UInt64, configVersion: UInt64?,
        waitSeconds: Int
    ) async throws -> [LivePublication]?
    func handled(eventSeqs: [UInt64]) async
    func releaseLiveSync(connectionId: String) async
}
