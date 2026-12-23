import Foundation
@testable import MeatboxCore
import Testing

@Test func cloudKitAlertDecisionTable() throws {
    let requests = try mixedRequests()
    let open = requests[1]
    let firstSave = try Timestamp("2026-06-10T00:00:00Z").date
    let earlier = try Timestamp("2026-06-09T00:00:00Z")
    let later = try Timestamp("2026-06-11T00:00:00Z")
    let cases: [(DecisionRequest, Bool)] = [
        (open, true),
        (open.updating(.answered), false),
        (open.updating(.reference), false),
        (open.updating(.open, updatedAt: earlier), false),
        (open.updating(.open, updatedAt: later), true),
    ]
    for (request, expected) in cases {
        #expect(CloudKitAlertDecision.alertable(request, after: firstSave,
                                                now: firstSave.addingTimeInterval(43200)) ==
                expected)
    }
}

@Test func cloudKitAlertKeyTable() throws {
    let request = try mixedRequests()[1]
    let account = request.authority.recipientId
    let same = CloudKitAlertDecision.key(account: account, request: request)
    let later = try Timestamp("2026-06-10T12:00:00Z")
    let updated = request.updating(.open, updatedAt: later)
    #expect(same == CloudKitAlertDecision.key(account: account, request: request))
    #expect(same != CloudKitAlertDecision.key(account: account, request: updated))
}
