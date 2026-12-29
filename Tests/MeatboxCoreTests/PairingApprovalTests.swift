import Foundation
@testable import MeatboxCore
import os
import Testing

struct PairingDecision: Sendable {
    var purpose: String? = "publisher"
    var approve = true
    var status = "200 OK"
}

@MainActor @Test(.timeLimit(.minutes(1)), arguments: [
    (.init(), 1),
    (.init(approve: false), 0),
    (.init(purpose: nil), 0),
    (.init(status: "404 Not Found"), 0),
    (.init(status: "500 Internal Server Error"), 0),
] as [(PairingDecision, Int)])
func onlyAnApprovedPublisherRefreshes(decision: PairingDecision, expected: Int) async throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let decisions = OSAllocatedUnfairLock(initialState: 0)
    let target = decision.purpose.map { #","purpose":"\#($0)","environmentId":"studio""# } ?? ""
    let server = try RoutingServer { line in
        let (code, body): (String, String)
        if line.hasPrefix("GET /v1/pair/requests?") {
            guard decisions.withLock({ $0 }) == 0 else { return nil }
            (code, body) = ("200 OK", """
            {"requests":[{"requestId":"pair","deviceName":"Studio","proposedCredentialId":"cred",
            "proposedTokenHash":"hash","expiresAt":"2099-01-01T00:00:00Z"\(target)}]}
            """)
        } else if line.hasPrefix("POST /v1/pair/requests/pair/decision ") {
            decisions.withLock { $0 += 1 }
            (code, body) = (decision.status, #"{"code":"synthetic","message":"synthetic"}"#)
        } else {
            (code, body) = ("304 Not Modified", "")
        }
        return "HTTP/1.1 \(code)\r\nX-Meatbox-Account-Id: synthetic\r\nConnection: close\r\n"
            + "Content-Length: \(body.utf8.count)\r\n\r\n" + body
    }
    defer { withExtendedLifetime(server) {} }
    let transport = try await server.transport(root: root)
    let account = try await ServerAccount(
        id: AccountId("synthetic"), name: "Example", endpoint: transport.endpoint,
        key: serverSigningKey.publicKey.rawRepresentation.base64URL
    )
    let approval = PairingApproval()
    defer { approval.stop() }
    var refreshes = 0
    await withCheckedContinuation { presented in
        approval.start(transport, resolveAccount: { _ in account },
                       present: { presented.resume() }, approved: { refreshes += 1 })
    }
    await approval.decide(decision.approve)
    #expect(decisions.withLock { $0 } == 1)
    #expect(refreshes == expected)
}
