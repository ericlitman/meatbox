import CloudKit
import Foundation
@testable import MeatboxCore
import Testing

struct CloudAlertPolicyTests {
    @Test func followsTheAlertPolicySinceThePhoneAsked() throws {
        let request = try mixedRequests()[1]
        let account = request.authority.recipientId
        let asked = try Timestamp("2026-06-10T00:00:00Z")
        let earlier = try Timestamp("2026-06-09T00:00:00Z")
        let later = try Timestamp("2026-06-11T00:00:00Z")
        func content(
            _ state: RequestState, _ updatedAt: Timestamp,
            change: (inout InboxCache) -> Void = { _ in }
        ) throws -> CloudAlertContent? {
            let request = try request.updating(state, updatedAt: updatedAt)
            var cache = InboxCache()
            try cache.reset(snapshot([request], cursor: 1), account: account)
            change(&cache)
            return try CloudAlertPolicy.content(for: request, in: cache, account: account,
                                                since: asked.date, now: later.date)
        }
        #expect(try content(.open, asked)?.body == "What would you change?")
        #expect(try content(.open, later) != nil)
        #expect(try content(.open, earlier) == nil)
        #expect(try content(.answered, later) == nil)
        #expect(try content(.reference, later) == nil)
        #expect(try content(.open, later) { $0.muted.insert(request.identity.projectId) } == nil)
        #expect(try content(.open, later) {
            $0.snoozed[request.identity.requestId] = Date.distantFuture
        } == nil)
    }

    @Test func onlyACurrentInboxSettlesAnAlert() throws {
        let asked = try altered(mixedRequests()[1], field: "revision", key: "expiresAt",
                                value: .string("2026-06-12T00:00:00Z"))
        let account = asked.authority.recipientId
        let event = NotificationEvent(request: asked, eventSeq: 2)
        let republished = try Timestamp("2026-06-11T00:00:00Z")
        func settles(
            _ requests: [DecisionRequest], cursor: UInt64 = 2, at now: Date = republished.date,
            change: (inout InboxCache) -> Void = { _ in }
        ) throws -> Bool {
            var cache = InboxCache()
            try cache.reset(snapshot(requests, cursor: cursor), account: account)
            change(&cache)
            return cache.settles(event, at: now)
        }
        #expect(try !settles([asked]))
        #expect(try !settles([asked]) { $0.muted.insert(asked.identity.projectId) })
        #expect(try !settles([asked]) {
            $0.snoozed[asked.identity.requestId] = Date.distantFuture
        })
        #expect(try !settles([]))
        #expect(try !settles([asked.updating(.answered)], cursor: 1))
        #expect(try settles([asked.updating(.answered)]))
        #expect(try settles([asked.updating(.waitingForReply)]))
        #expect(try settles([asked.updating(.open, updatedAt: republished)]))
        #expect(try settles([asked], at: Date.distantFuture))
    }

    @Test func keyChangesOnlyWithAPublication() throws {
        let request = try mixedRequests()[1]
        let republished = try request.updating(
            .open, updatedAt: Timestamp("2026-06-11T00:00:00Z")
        )
        #expect(CloudAlertPolicy.key(for: request) == CloudAlertPolicy.key(for: request))
        #expect(CloudAlertPolicy.key(for: request) != CloudAlertPolicy.key(for: republished))
    }

    @Test @MainActor func showsOnceWhenTheInboxIsNotCurrent() async throws {
        let harness = try ControllerHarness()
        await harness.register()
        let event = NotificationEvent(request: harness.request, eventSeq: 1)
        #expect(harness.store.freshness != .live)
        #expect(await harness.controller.receiveCloudAlert(event, projectId: nil, title: "Atelier",
                                                           body: "text"))
        #expect(harness.center.refreshCalls == 0)
        #expect(await harness.refresh(for: event))
        #expect(await !harness.controller.receiveCloudAlert(event, projectId: nil, title: "Atelier",
                                                            body: "text"))
        #expect(harness.center.alerts.isEmpty)
    }

    @Test(arguments: ["neither", "muted", "snoozed"]) @MainActor
    func followsThePhonesOwnMutesWithoutAConnection(scenario: String) async throws {
        let request = try mixedRequests()[1]
        let account = request.authority.recipientId
        let (requestId, projectId) = (request.identity.requestId, request.identity.projectId)
        let fixture = try ServiceFixture()
        var cache = InboxCache()
        try cache.reset(snapshot([request], cursor: 1), account: account)
        let content = try #require(try CloudAlertPolicy.content(
            for: request, in: cache, account: account, since: .distantPast,
            now: request.revision.updatedAt.date
        ))
        let probes = CardReadinessProbes(prepareSummary: { _, _ in }, prepareThumbnail: { _, _ in })
        let app = try SyncEngine(account: fixture.account, transport: fixture.transport)
        let harness = try ControllerHarness()
        switch scenario {
        case "muted":
            try await app.mute(projectId, muted: true)
            try await harness.store.engine.mute(projectId, muted: true)
        case "snoozed":
            try await app.snooze(requestId, until: .distantFuture)
            try await harness.store.engine.snooze(requestId, until: .distantFuture)
        default: break
        }
        #expect(fixture.processor(probes).silences(content) == (scenario != "neither"))
        try await harness.store.reloadFromDisk()
        let event = NotificationEvent(request: request, eventSeq: 1)
        #expect(harness.store.freshness != .live)
        #expect(await harness.controller.receiveCloudAlert(
            event, projectId: projectId, title: "Atelier", body: "text"
        ) == (scenario == "neither"))
    }

    @Test @MainActor func followsThePhonesSoundChoiceWithoutReadingTheQuestion() throws {
        let fixture = try ServiceFixture()
        let probes = CardReadinessProbes(prepareSummary: { _, _ in }, prepareThumbnail: { _, _ in })
        let processor = fixture.processor(probes)
        #expect(!processor.silences(nil))
        try fixture.storage.silenceAlerts(true)
        #expect(processor.silences(nil))
        try fixture.storage.silenceAlerts(false)
        #expect(!processor.silences(nil))
    }

    @Test @MainActor func staysQuietWhenTheInboxKnowsTheQuestionIsSettled() async throws {
        let request = try mixedRequests()[1]
        let harness = try ControllerHarness([request.updating(.answered)], cursor: 2)
        await harness.register()
        #expect(await harness.refresh())
        let event = NotificationEvent(request: request, eventSeq: 1)
        #expect(await !harness.controller.receiveCloudAlert(event, projectId: nil, title: "Atelier",
                                                            body: "text"))
    }

    @Test func subscriptionOmitsSoundNameForProductionSchemaCompatibility() {
        let info = CloudKitAlerts.subscriptionNotificationInfo()
        #expect(info.title == "Meatbox")
        #expect(info.alertBody == "New decision waiting")
        #expect(info.shouldSendMutableContent == true)
        #expect(info.soundName == nil)
    }

    @Test(arguments: [false, true]) @MainActor
    func cloudAlertExpirationKeepsFallbackSoundChoice(silent: Bool) async throws {
        let fixture = try ServiceFixture()
        try fixture.storage.silenceAlerts(silent)
        let probes = CardReadinessProbes(prepareSummary: { _, _ in }, prepareThumbnail: { _, _ in })
        let processor = fixture.processor(probes)
        let (started, markStarted) = AsyncStream<Void>.makeStream()
        let result = await withCheckedContinuation { continuation in
            let delivery = NotificationServiceDelivery { continuation.resume(returning: $0) }
            Task.detached {
                for await _ in started {}
                delivery.expire()
            }
            delivery.start { _ in
                await processor.processCloudAlert(
                    fallbackTitle: "Meatbox", fallbackBody: "New decision waiting",
                    delivery: delivery
                ) {
                    markStarted.finish()
                    try await Task.sleep(for: .seconds(60))
                    return nil
                }
            }
        }
        #expect(result == .replacement(NotificationServiceContent(
            title: "Meatbox", body: "New decision waiting", badge: nil, keepSound: !silent
        )))
    }

    @Test @MainActor func deletedCloudAlertSilencesAndReplacesBody() async throws {
        let fixture = try ServiceFixture()
        let probes = CardReadinessProbes(prepareSummary: { _, _ in }, prepareThumbnail: { _, _ in })
        let processor = fixture.processor(probes)
        let result = await withCheckedContinuation { continuation in
            let delivery = NotificationServiceDelivery { continuation.resume(returning: $0) }
            delivery.start { _ in
                await processor.processCloudAlert(
                    fallbackTitle: "Meatbox", fallbackBody: "New decision waiting",
                    delivery: delivery
                ) {
                    throw CKError(.unknownItem)
                }
            }
        }
        #expect(result == .replacement(NotificationServiceContent(
            title: "Meatbox", body: "No longer active", badge: nil, keepSound: false
        )))
    }
}
