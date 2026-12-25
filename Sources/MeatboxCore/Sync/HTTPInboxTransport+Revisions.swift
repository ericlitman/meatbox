import Foundation

public extension HTTPInboxTransport {
    internal func revision(_ id: RequestId, number: UInt32) async throws -> DecisionRequest {
        struct Detail: Decodable {
            let request: VersionedDecisionRequest
        }
        var call = try await resource(id, "revisions")
        call.url = call.url?.appending(component: String(number))
        let detail: Detail = try await read(call)
        guard case let .supported(original) = detail.request
        else { throw InboxError.invalidAction("Update Meatbox") }
        return original
    }

    func revisions(_ id: RequestId) async throws -> [DecisionRequest] {
        struct History: Decodable {
            let revisions: [VersionedDecisionRequest]
        }
        let history: History = try await read(resource(id, "revisions"))
        return history.revisions.compactMap {
            if case let .supported(request) = $0 {
                return request
            }
            return nil
        }
    }
}
