import Foundation
@testable import MeatboxCore
import Testing

struct CloudAlertPolicyTests {
    @Test func alertsForPublishedRequestsSinceThePhoneAsked() throws {
        let open = try mixedRequests()[1]
        let asked = try Timestamp("2026-06-10T00:00:00Z")
        let earlier = try Timestamp("2026-06-09T00:00:00Z")
        let later = try Timestamp("2026-06-11T00:00:00Z")
        let cases: [(DecisionRequest, Bool)] = [
            (open.updating(.open, updatedAt: asked), true),
            (open.updating(.open, updatedAt: later), true),
            (open.updating(.reference, updatedAt: later), true),
            (open.updating(.answered, updatedAt: later), false),
            (open.updating(.open, updatedAt: earlier), false),
        ]
        for (request, expected) in cases {
            #expect(CloudAlertPolicy.alertable(request, since: asked.date, now: later.date)
                == expected)
        }
    }

    @Test func keyChangesOnlyWithAPublication() throws {
        let request = try mixedRequests()[1]
        let republished = try request.updating(
            .open, updatedAt: Timestamp("2026-06-11T00:00:00Z")
        )
        #expect(CloudAlertPolicy.key(for: request) == CloudAlertPolicy.key(for: request))
        #expect(CloudAlertPolicy.key(for: request) != CloudAlertPolicy.key(for: republished))
    }
}
