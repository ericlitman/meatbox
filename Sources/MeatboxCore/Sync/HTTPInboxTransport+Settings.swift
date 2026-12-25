import Foundation

public extension HTTPInboxTransport {
    func setShowRealAfterPreviews(_ enabled: Bool) async throws {
        let body = try JSONEncoder().encode(["showRealAfterPreviews": enabled])
        let call = try await request("v1/config", method: "PATCH", body: body)
        _ = try await send(call, accepting: [204])
    }
}
