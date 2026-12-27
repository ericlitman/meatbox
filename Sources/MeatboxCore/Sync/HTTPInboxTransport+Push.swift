import Foundation

public protocol PushInboxTransport: InboxTransport {
    func registerPush(_ registration: PushRegistration) async throws
    func deletePush(deviceId: DeviceId) async throws
    func setActiveReview(_ requestId: RequestId?, ttlSeconds: Int) async throws
    func notificationStatus() async throws -> PushStatus
    func replacementRequestId(for requestId: RequestId) async throws -> RequestId?
}

extension HTTPInboxTransport: PushInboxTransport {
    public func registerPush(_ registration: PushRegistration) async throws {
        let call = try await request("v1/devices/push", method: "PUT",
                                     body: JSONEncoder().encode(registration))
        _ = try await send(call, accepting: [204])
    }

    public func deletePush(deviceId: DeviceId) async throws {
        var call = try await request("v1/devices/push", method: "DELETE")
        var url = call.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        let value = deviceId.stringValue
            .addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        url?.percentEncodedQuery = "deviceId=" + (value ?? "")
        call.url = url?.url
        _ = try await send(call, accepting: [204])
    }

    public func setActiveReview(_ requestId: RequestId?, ttlSeconds: Int = 120) async throws {
        let body: Data
        if let requestId {
            guard (1 ... 120).contains(ttlSeconds)
            else { throw InboxError.invalidAction("This review can’t be marked active.") }
            body = try JSONSerialization.data(withJSONObject: [
                "requestId": requestId.stringValue, "ttlSeconds": ttlSeconds,
            ])
        } else {
            body = Data(#"{"requestId":null}"#.utf8)
        }
        _ = try await send(request("v1/devices/active-review", method: "PUT", body: body),
                           accepting: [204])
    }

    public func notificationStatus() async throws -> PushStatus {
        let (data, _) = try await send(request("v1/notifications/status"))
        return try JSONDecoder().decode(PushStatus.self, from: data)
    }

    public func replacementRequestId(for requestId: RequestId) async throws -> RequestId? {
        struct Detail: Decodable {
            let request: DecisionRequest
            let replacementRequestId: RequestId?
        }
        guard requestId.isPathSegment else { throw URLError(.badURL) }
        var call = try await request("v1/requests")
        call.url = call.url?.appending(component: requestId.stringValue)
        let (data, _) = try await send(call)
        let detail = try JSONDecoder().decode(Detail.self, from: data)
        guard detail.request.identity.requestId == requestId,
              detail.request.authority.recipientId == accountId,
              detail.request.revision.state == .superseded else { return nil }
        return detail.replacementRequestId
    }
}
