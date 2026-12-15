import Foundation
@testable import MeatboxCore
import TearPBT
import Testing

actor PushFixture: PushInboxTransport {
    nonisolated let accountId: AccountId?
    var current: SyncSnapshot
    var replacement: RequestId?
    private(set) var refreshes = 0
    private(set) var leases: [RequestId?] = []
    private(set) var registrations: [PushRegistration] = []
    private(set) var deletes = 0
    private var holdingRegistrations = false
    private var holdingSnapshot = false
    private var holdingDeletes = false
    private var failingDeletes = false
    private var provider = "configured"
    private var held: [CheckedContinuation<Void, Never>] = []

    init(_ initial: SyncSnapshot, account: AccountId) {
        accountId = account
        current = initial
    }

    var tokens: [String] {
        registrations.map(\.tokenHex)
    }

    func update(_ snapshot: SyncSnapshot, replacement: RequestId? = nil) {
        current = snapshot
        self.replacement = replacement
    }

    func holdRegistrations() {
        holdingRegistrations = true
    }

    func holdNextSnapshot() {
        holdingSnapshot = true
    }

    func holdDeletes() {
        holdingDeletes = true
    }

    func invalidateToken() {
        provider = "unregistered"
    }

    func failDeletes(_ failing: Bool) {
        failingDeletes = failing
    }

    func release() {
        holdingRegistrations = false
        holdingDeletes = false
        for continuation in held {
            continuation.resume()
        }
        held = []
    }

    private func hold() async {
        await withCheckedContinuation { held.append($0) }
    }

    func snapshot() async -> SyncSnapshot {
        refreshes += 1
        let captured = current
        if holdingSnapshot {
            holdingSnapshot = false
            await hold()
        }
        return captured
    }

    func replacementRequestId(for _: RequestId) -> RequestId? {
        replacement
    }

    func setActiveReview(_ requestId: RequestId?, ttlSeconds _: Int) {
        leases.append(requestId)
    }

    func registerPush(_ registration: PushRegistration) async {
        registrations.append(registration)
        if holdingRegistrations {
            await hold()
        }
    }

    func deletePush() async throws {
        deletes += 1
        if holdingDeletes {
            await hold()
        }
        if failingDeletes {
            throw URLError(.notConnectedToInternet)
        }
    }

    func notificationStatus() throws -> PushStatus {
        let data = Data("""
        {"pushAvailable":true,"registered":true,"pushEnabled":true,
        "providerStatus":"\(provider)","lastApnsAcceptedAt":"2026-06-10T12:00:00Z"}
        """.utf8)
        return try JSONDecoder().decode(PushStatus.self, from: data)
    }

    func changes(cursor _: UInt64) throws -> SyncPage {
        throw InboxError.invalidCursor
    }

    func config(etag _: String?) -> (config: InboxConfig, etag: String)? {
        nil
    }

    func submit(_: PendingSubmission) throws -> SubmissionReceipt {
        throw InboxError.invalidAction("Notifications have no authority")
    }
}

@MainActor
final class NotificationFixture: NotificationCenterClient {
    var events: [String: NotificationEvent] = [:]
    var alerts: [NotificationAlert] = []
    var badge: Int?
    var allowed = true
    func attach(_: NotificationController) {}
    var determined = true
    var prompts = 0
    var registrations = 0

    func register() {
        registrations += 1
    }

    func permission(request: Bool) -> NotificationPermission {
        if request {
            prompts += 1
            determined = true
        }
        guard determined else { return .undetermined }
        return allowed ? .authorized : .denied
    }

    func setBadge(_ count: Int) {
        badge = count
    }

    func delivered() -> [String: NotificationEvent] {
        events
    }

    func remove(_ identifiers: [String]) {
        for identifier in identifiers {
            events[identifier] = nil
        }
    }

    func present(_ alert: NotificationAlert) {
        alerts.append(alert)
    }
}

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
        state.enabled = true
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
        case 6: state.enabled.toggle()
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
        let expected = !switched && current && eligible && state.enabled && !reading
            && !seen.contains(event)
        if expected {
            seen.insert(event)
        }
        let alert = policy.alert(for: event, activeAccountId: active, cache: cache,
                                 state: state, now: now)
        try context.assert((alert != nil) == expected)
        if let alert {
            try context.assert(alert.title == "Meatbox" && alert.body == "New decision waiting")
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
        case (_, .answered): .receipt(event.requestId)
        case (_, .cancelled): .unavailable(.cancelled)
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
    let nextId = replacement.identity.requestId
    await server.update(snapshot([base.updating(.superseded), replacement], cursor: 4),
                        replacement: nextId)
    #expect(await resolve() == .review(nextId, revision: replacement.revision.revision))
    await server.update(snapshot([base.updating(.expired)], cursor: 5))
    #expect(await resolve() == .unavailable(.expired))
    let artifact = try #require(requests.first { InteractionKind($0.interaction) == .artifact })
    var cache = InboxCache()
    try cache.reset(snapshot([artifact, base], cursor: 5), account: account)
    var state = NotificationState()
    state.enabled = true
    state.permission = .authorized
    state.previewMode = .hidden
    var policy = NotificationPolicyEngine()
    let quiet = NotificationEvent(request: artifact, eventSeq: 3)
    #expect(policy.alert(for: quiet, activeAccountId: account, cache: cache, state: state) == nil)
    let alert = policy.alert(for: event, activeAccountId: account, cache: cache, state: state)
    #expect(alert?.title == "Meatbox" && alert?.body == nil)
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
        platform: .ios, environment: .sandbox, preferences: defaults
    )
    await controller.setEnabled(true)
    controller.registrationFailed(NSError(domain: NSCocoaErrorDomain, code: 3000))
    #expect(controller.state.registration == .missingEntitlement)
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
    #expect(await !controller.foregroundPush(event, title: "Meatbox",
                                             body: "New decision waiting"))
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
    #expect(controller.route == .receipt(event.requestId))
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
    state.enabled = true
    #expect(state.statusText == "Connecting…")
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
    state.enabled = false
    state.registration = .removalPending
    #expect(state.statusText == "Turning off…")
}
