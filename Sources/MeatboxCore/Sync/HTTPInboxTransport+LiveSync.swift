import Foundation

extension HTTPInboxTransport: LiveSyncTransport {
    public func waitForPublications(
        connectionId: String, cursor: UInt64, seenSeq: UInt64, configVersion: UInt64?,
        waitSeconds: Int
    ) async throws -> [LivePublication]? {
        struct Wait: Encodable {
            let connectionId: String
            let cursor: UInt64
            let seenSeq: UInt64
            let configVersion: UInt64?
            let waitSeconds: Int
        }
        struct Reply: Decodable {
            let publications: [LivePublication]
        }
        let wait = Wait(connectionId: connectionId, cursor: cursor, seenSeq: seenSeq,
                        configVersion: configVersion, waitSeconds: waitSeconds)
        let call = try await request("v1/sync/wait", method: "POST",
                                     body: JSONEncoder().encode(wait))
        guard let data = try await sendOptional(call) else { return nil }
        return try JSONDecoder().decode(Reply.self, from: data).publications
    }

    public func handled(eventSeqs: [UInt64]) async {
        let call = try? await request("v1/sync/handled", method: "POST",
                                      body: JSONEncoder().encode(["eventSeqs": eventSeqs]))
        if let call {
            _ = try? await send(call, accepting: [204])
        }
    }

    public func releaseLiveSync(connectionId: String) async {
        let query = [URLQueryItem(name: "connectionId", value: connectionId)]
        guard var call = try? await request("v1/sync/wait", method: "DELETE", query: query)
        else { return }
        call.timeoutInterval = 5
        _ = try? await send(call, accepting: [204])
    }
}
