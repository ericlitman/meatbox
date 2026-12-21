import Foundation
@testable import MeatboxCore
import TearPBT
import Testing

private struct NotificationModel {
    let original: DecisionRequest
    let other: AccountId
    var request: DecisionRequest
    var now: Date
    var state = NotificationState()
    var switched = false
    var cursor: UInt64 = 1
    var events: [NotificationEvent]
    var seen = Set<NotificationEvent>()
    var policy = NotificationPolicyEngine()

    init(_ base: DecisionRequest) throws {
        original = base
        request = base
        other = try AccountId("other")
        now = try Timestamp("2026-06-10T12:00:00Z").date
        state.permission = .authorized
        events = [NotificationEvent(request: base, eventSeq: 1)]
    }

    mutating func step(_ command: Int) throws {
        switch command {
        case 0:
            let revision = request.revision.revision + 1
            request = try altered(original, field: "revision", key: "revision",
                                  value: .number(Decimal(revision)))
            cursor += 1
            events.append(NotificationEvent(request: request, eventSeq: cursor))
        case 1:
            state.review = ActiveReview(requestId: request.identity.requestId,
                                        expiresAt: now.addingTimeInterval(60))
        case 2: now.addTimeInterval(61)
        case 3: request = request.updating(.answered)
        case 4: request = request.updating(.cancelled)
        case 5: switched.toggle()
        case 6: state.permission = state.permission == .authorized ? .denied : .authorized
        case 7: state.review = nil
        default: break
        }
    }

    mutating func verify(_ command: Int, context: PropertyContext) async throws {
        let event = events[command >= 9 ? command % events.count : events.count - 1]
        let account = original.authority.recipientId
        let active = switched ? other : account
        var cache = InboxCache()
        let live = snapshot([request], cursor: cursor)
        try cache.reset(live, account: account)
        let eligible = request.revision.state == .open
        let current = event.revision == request.revision.revision
        let reading = (state.review?.expiresAt ?? .distantPast) > now
        let expected = !switched && current && eligible && !reading
            && state.permission == .authorized && !seen.contains(event)
        if expected {
            seen.insert(event)
        }
        let alert = policy.alert(for: event, activeAccountId: active, cache: cache,
                                 state: state, now: now)
        try context.assert((alert != nil) == expected)
        if let alert {
            try context.assert(alert.title == "Atelier" && alert.body == "What would you change?")
        }
        let duplicate = policy.alert(for: event, activeAccountId: active, cache: cache,
                                     state: state, now: now)
        try context.assert(duplicate == nil)
        let changes = NotificationPolicyEngine.reconciliation(
            cache: cache, freshness: .live, accountId: account, delivered: ["test": event], now: now
        )
        try context.assert(changes.badge == (eligible ? 1 : 0))
        try context.assert(changes.remove.isEmpty == (eligible && current))
        let server = PushFixture(live, account: account)
        let route = await NotificationRouteResolver.resolve(
            event, transport: server, activeAccountId: { active }, now: { now }
        )
        let refreshes = await server.refreshes
        try context.assert(refreshes == (switched ? 0 : 1))
        let expectedRoute: NotificationRoute = switch (switched, request.revision.state) {
        case (true, _): .unavailable(.wrongAccount)
        case (_, .answered): .receipt(event.requestId, revision: request.revision.revision,
                                      state: request.revision.state)
        case (_, .cancelled): .receipt(event.requestId, revision: request.revision.revision,
                                       state: request.revision.state)
        default: .review(event.requestId, revision: request.revision.revision)
        }
        try context.assert(route == expectedRoute)
    }
}

@Test func notificationPolicyModel() async throws {
    let base = try mixedRequests()[1]
    let commands = Gen.array(Gen.int(in: 0 ... 16), minLength: 3, maxLength: 36)
    try await checkPropertyAsync(commands, seed: 1717, maxRuns: 64) { context, actions in
        var model = try NotificationModel(base)
        for action in actions {
            try model.step(action)
            try await model.verify(action, context: context)
        }
    }
}

@Test @MainActor func notificationRoutesAndPrivacy() async throws {
    let requests = try mixedRequests()
    let base = requests[1]
    let event = NotificationEvent(request: base, eventSeq: 2)
    let account = event.accountId
    let server = PushFixture(snapshot([base]), account: account)
    func resolve() async -> NotificationRoute {
        await NotificationRouteResolver.resolve(event, transport: server,
                                                activeAccountId: { account })
    }
    #expect(await resolve() == .unavailable(.refreshFailed))
    let replacement = try altered(base, field: "identity", key: "requestId",
                                  value: .string("replacement"))
    await server.update(snapshot([base.updating(.superseded), replacement], cursor: 4),
                        replacement: replacement.identity.requestId)
    #expect(await resolve() == .receipt(event.requestId, revision: event.revision,
                                        state: .superseded))
    await server.update(snapshot([base.updating(.expired)], cursor: 5))
    #expect(await resolve() == .receipt(event.requestId, revision: event.revision,
                                        state: .expired))
    let artifact = try #require(requests.first { InteractionKind($0.interaction) == .artifact })
    var cache = InboxCache()
    try cache.reset(snapshot([artifact, base], cursor: 5), account: account)
    var state = NotificationState()
    state.permission = .authorized
    var policy = NotificationPolicyEngine()
    let quiet = NotificationEvent(request: artifact, eventSeq: 3)
    #expect(policy.alert(for: quiet, activeAccountId: account, cache: cache, state: state) == nil)
    let alert = policy.alert(for: event, activeAccountId: account, cache: cache, state: state)
    #expect(alert?.title == "Atelier" && alert?.body == "What would you change?")
    let stale = NotificationPolicyEngine.reconciliation(
        cache: cache, freshness: .stale, accountId: account, delivered: ["quiet": quiet]
    )
    #expect(stale.badge == nil && stale.remove.isEmpty)
}

@Test @MainActor func registrationAndReconciliation() async throws {
    let request = try mixedRequests()[1]
    let account = request.authority.recipientId
    let server = PushFixture(snapshot([request]), account: account)
    let center = NotificationFixture()
    let name = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let controller = try NotificationController(
        transport: server, center: center, deviceId: DeviceId("test"),
        platform: .ios, environment: .sandbox, foreground: { true }, preferences: defaults
    )
    await controller.reconnect()
    controller.registrationFailed(NSError(domain: NSCocoaErrorDomain, code: 3000))
    #expect(controller.state.registration == .missingEntitlement)
    #expect(controller.state.statusText ==
        "Alerts need the App Store or TestFlight build.")
    await controller.didRegister(Data([0, 255]))
    await controller.didRegister(Data([1]))
    #expect(await server.tokens == ["00ff", "01"])
    #expect(controller.state.serverAcceptedAt != nil && controller.state.clientObservedAt == nil)
    let event = NotificationEvent(request: request, eventSeq: 1)
    var cache = InboxCache()
    try cache.reset(snapshot([request]), account: account)
    let change = SyncChange(seq: 1, request: .supported(request), deliveryState: nil, draft: nil)
    await controller.foregroundSync(change, cache: cache)
    #expect(center.alerts.count == 1)
    #expect(await !controller.foregroundPush(event, title: "Atelier",
                                             body: "What would you change?"))
    center.events = ["one": event]
    await controller.reconnect()
    #expect(center.badge == 1 && controller.state.clientObservedAt != nil)
    let surface = UUID()
    await controller.setActiveReview(event.requestId, surface: surface)
    await controller.readerDismissed(surface: surface)
    #expect(await server.leases == [event.requestId, nil])
    await server.update(snapshot([request.updating(.answered)], cursor: 2))
    await controller.reconnect()
    #expect(center.badge == 0 && center.events.isEmpty)
    await controller.tapped(event)
    #expect(controller.route == .receipt(event.requestId, revision: event.revision,
                                         state: .answered))
    center.allowed = false
    await controller.reconnect()
    #expect(controller.state.permission == .denied)
    #expect(await server.deletes == 1)
    await controller.disconnect()
    #expect(controller.route == nil && controller.state.registration == .disabled)
}

@Test func cursorLogMatchesPushEvent() throws {
    let request = try mixedRequests()[1]
    let value = try JSONValue(encoding: request)
    let row = JSONValue.object(["seq": .number(9), "request": value])
    let data = try JSONEncoder().encode(row)
    let change = try JSONDecoder().decode(SyncChange.self, from: data)
    #expect(NotificationEvent(change: change) == NotificationEvent(request: request, eventSeq: 9))
}

@Test func effectiveDeliveryRequiresPermissionRegistrationAndProvider() throws {
    var state = NotificationState()
    #expect(state.statusText == "Connecting to notifications…")
    state.registration = .registered
    state.permission = .authorized
    #expect(state.statusText != "On")
    let data = Data("""
    {"pushAvailable":true,"registered":true,"pushEnabled":true,"providerStatus":"configured"}
    """.utf8)
    state.capability = try JSONDecoder().decode(PushStatus.self, from: data)
    #expect(state.statusText == "On")
    state.permission = .provisional
    #expect(state.statusText == "Delivered quietly")
    state.permission = .denied
    #expect(state.statusText == "Blocked by iOS")
    state.platform = .macos
    #expect(state.statusText == "Blocked by macOS")
    state.permission = .authorized
    state.registration = .removalPending
    #expect(state.statusText == "Turning off…")
}

private func capability(available: Bool, provider: String = "configured") throws -> PushStatus {
    let data = Data("""
    {"pushAvailable":\(available),"registered":true,"pushEnabled":true,
    "providerStatus":"\(provider)"}
    """.utf8)
    return try JSONDecoder().decode(PushStatus.self, from: data)
}

@Test func deliveryNeedsAuthorizedRegistrationAndServerPush() throws {
    var state = NotificationState()
    state.permission = .authorized
    state.capability = try capability(available: true)
    #expect(state.statusText != "On")
    for registration in [PushRegistrationState.registering, .unavailable, .missingEntitlement] {
        state.registration = registration
        #expect(state.statusText != "On")
    }
    state.registration = .registered
    #expect(state.statusText == "On")
    state.capability = nil
    #expect(state.canRetry)
    state.capability = try capability(available: false)
    #expect(state.statusText == "This server isn’t sending alerts")
    state.capability = try capability(available: true, provider: "disabled")
    #expect(state.statusText == "This server isn’t sending alerts")
    state.capability = try capability(available: true, provider: "failed")
    #expect(state.canRetry)
    #expect(state.statusText == "Couldn’t register")
    state.capability = try capability(available: true)
    #expect(!state.canRetry)
    #expect(state.statusText == "On")
}

@Test func notificationCopyTable() throws {
    let exact = String(repeating: "🌲", count: 160)
    let long = String(repeating: "🌲", count: 161)
    let clipped = String(repeating: "🌲", count: 159) + "…"
    let accents = String(repeating: "e\u{301}", count: 79)
    let escaped = "\"\\\u{1}"
    let rows = [
        (["projectDisplay": "  Field\u{a0} Notes ", "question": " Ship\n now? ",
          "title": "Ignored", "lead": " After\t review ", "summary": "Later"],
         false, "Field Notes", "Ship now? After review"),
        (["projectDisplay": " ", "question": "\t", "title": " Go? ",
          "lead": "\n", "summary": " Today "], false, "Meatbox", "Go? Today"),
        (["projectDisplay": "App", "question": "A B", "lead": " A\nB ", "summary": "C"],
         false, "App", "A B"),
        (["projectDisplay": "App", "question": "é", "lead": "e\u{301}"],
         false, "App", "é e\u{301}"),
        (["projectDisplay": "App", "question": "", "summary": "Only detail"],
         true, "App", "Only detail"),
        (["projectDisplay": "", "question": ""], false, "Meatbox", "New decision waiting"),
        (["projectDisplay": "", "question": " "], true, "Meatbox", "New update ready"),
        (["projectDisplay": exact, "question": exact], false, exact, exact),
        (["projectDisplay": long, "question": long], false, clipped, clipped),
        (["projectDisplay": "App", "question": accents, "lead": "xy"],
         false, "App", accents + "…"),
        (["projectDisplay": "App", "question": "Ship?", "lead": long],
         false, "App", "Ship? " + String(repeating: "🌲", count: 153) + "…"),
        (["projectDisplay": escaped, "question": escaped], false, escaped, escaped),
    ]
    for (input, artifact, title, body) in rows {
        let presentation = try JSONDecoder().decode(Presentation.self,
                                                    from: JSONEncoder().encode(input))
        let copy = presentation.notificationCopy(artifact: artifact)
        #expect(copy.title.utf8.elementsEqual(title.utf8))
        #expect(copy.body.utf8.elementsEqual(body.utf8))
    }
}
