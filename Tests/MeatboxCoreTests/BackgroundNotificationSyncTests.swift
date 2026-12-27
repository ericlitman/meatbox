import Foundation
@testable import MeatboxCore
import Testing

@MainActor
struct BackgroundNotificationSyncTests {
    private func foreign(_ event: NotificationEvent) throws -> NotificationEvent {
        var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(event))
            as? [String: Any])
        fields["accountId"] = "other"
        return try #require(NotificationEvent(userInfo: fields))
    }

    private func sync(
        _ fixture: ServiceFixture, _ center: NotificationFixture,
        commit: @escaping (AccountId) -> Bool = { _ in true }
    ) -> BackgroundNotificationSync {
        BackgroundNotificationSync(
            center: center, storage: { fixture.storage }, credentials: { _ in fixture.credentials },
            transport: { _, _, _ in fixture.transport }, shouldCommit: commit
        )
    }

    @Test(arguments: [RequestState.answered, .cancelled, .superseded, .handledElsewhere,
                      .waitingForReply, .expired])
    func settledLeavesOthersStay(state: RequestState) async throws {
        let fixture = try ServiceFixture(state)
        let center = NotificationFixture()
        center.badge = 1
        center.events = try ["settled": fixture.event, "foreign": foreign(fixture.event)]
        #expect(await sync(fixture, center).run() == .newData)
        #expect(Set(center.events.keys) == ["foreign"])
        #expect(center.badge == 0)
        #expect(await fixture.transport.calls == ["snapshot", "changes"])
    }

    @Test func openCardStays() async throws {
        let fixture = try ServiceFixture()
        let center = NotificationFixture()
        center.events = ["open": fixture.event]
        #expect(await sync(fixture, center).run() == .newData)
        #expect(Set(center.events.keys) == ["open"])
        #expect(center.badge == 1)
    }

    @Test func completionWaitsForBadge() async throws {
        let fixture = try ServiceFixture(.answered)
        let center = NotificationFixture()
        center.events = ["settled": fixture.event]
        center.holdingBadges = true
        var finished = false
        let run = Task {
            let result = await sync(fixture, center).run()
            finished = true
            return result
        }
        try await waitUntil("the badge update to be held") { center.heldBadge != nil }
        for _ in 0 ..< 100 {
            await Task.yield()
        }
        #expect(!finished && center.events.isEmpty)
        center.releaseBadge()
        #expect(await run.value == .newData)
    }

    @Test(arguments: ["unpaired", "offline", "switched"])
    func unsafeWakeLeavesAlerts(scenario: String) async throws {
        let fixture = try ServiceFixture(.answered)
        let center = NotificationFixture()
        center.badge = 1
        center.events = ["settled": fixture.event]
        if scenario == "unpaired" {
            fixture.credentials.setToken(nil, for: fixture.event.accountId)
        }
        if scenario == "offline" {
            await fixture.transport.fail("offline")
        }
        var checks = 0
        let result = await sync(fixture, center) { _ in
            checks += 1
            return scenario != "switched" || checks == 1
        }.run()
        #expect(result == (scenario == "offline" ? .failed : .noData))
        #expect(Set(center.events.keys) == ["settled"] && center.badge == 1)
    }
}
