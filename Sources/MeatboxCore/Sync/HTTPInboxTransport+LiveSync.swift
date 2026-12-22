import Foundation

extension HTTPInboxTransport: LiveSyncTransport {
    private struct Lease: Encodable {
        let sessionId: String?
        let ackSeq: UInt64?
        let leaseSeconds: Int
    }

    public func openLiveSync(
        leaseSeconds: Int
    ) async throws -> LiveSyncOutcome<LiveSyncSessionState> {
        try await lease(Lease(sessionId: nil, ackSeq: nil, leaseSeconds: leaseSeconds))
    }

    public func updateLiveSync(
        sessionId: String, ackSeq: UInt64?, leaseSeconds: Int
    ) async throws -> LiveSyncOutcome<LiveSyncSessionState> {
        try await lease(Lease(sessionId: sessionId, ackSeq: ackSeq, leaseSeconds: leaseSeconds))
    }

    private func lease(_ lease: Lease) async throws -> LiveSyncOutcome<LiveSyncSessionState> {
        let call = try await request("v1/sync/events", method: "PUT",
                                     body: JSONEncoder().encode(lease))
        guard let data = try await sendOptional(call) else { return .unsupported }
        return try .value(JSONDecoder().decode(LiveSyncSessionState.self, from: data))
    }

    public func pollLiveSync(
        sessionId: String, cursor: UInt64, afterSeq: UInt64, configVersion: UInt64?,
        waitSeconds: Int
    ) async throws -> LiveSyncOutcome<LiveSyncPollResult> {
        var query = [
            URLQueryItem(name: "sessionId", value: sessionId),
            URLQueryItem(name: "cursor", value: String(cursor)),
            URLQueryItem(name: "afterSeq", value: String(afterSeq)),
            URLQueryItem(name: "waitSeconds", value: String(waitSeconds)),
        ]
        if let configVersion {
            query.append(URLQueryItem(name: "configVersion", value: String(configVersion)))
        }
        let call = try await request("v1/sync/events", query: query)
        guard let data = try await sendOptional(call) else { return .unsupported }
        return try .value(JSONDecoder().decode(LiveSyncPollResult.self, from: data))
    }

    public func releaseLiveSync(sessionId: String) async {
        let query = [URLQueryItem(name: "sessionId", value: sessionId)]
        _ = try? await sendOptional(request("v1/sync/events", method: "DELETE", query: query),
                                    accepting: 204)
    }
}
