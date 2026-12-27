import Foundation
@testable import MeatboxCore
import Testing

actor PushFixture: PushInboxTransport {
    nonisolated let accountId: AccountId?
    var current: SyncSnapshot
    var replacement: RequestId?
    private(set) var snapshots = 0
    private(set) var changes = 0
    private var log: [SyncChange] = []
    private var holdingChanges = false
    private var failingChanges = false
    private(set) var leases: [RequestId?] = []
    private(set) var registrations: [PushRegistration] = []
    private(set) var deletedDevices: [DeviceId] = []
    private var holdingRegistrations = false
    private(set) var holdingStatus = false
    private var holdingDeletes = false
    private var failingDeletes = false
    private var failingRegistrations = false
    private var provider: String? = "configured"
    private var held: [CheckedContinuation<Void, Never>] = []

    init(_ initial: SyncSnapshot, account: AccountId?) {
        accountId = account
        current = initial
    }

    var tokens: [String] {
        registrations.map(\.tokenHex)
    }

    var deletes: Int {
        deletedDevices.count
    }

    func deleted(
        _ count: Int, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        try await waitUntil("\(count) device removals, saw \(deletes)",
                            sourceLocation: sourceLocation) { deletes >= count }
    }

    func update(_ snapshot: SyncSnapshot, replacement: RequestId? = nil) {
        current = snapshot
        self.replacement = replacement
    }

    func holdRegistrations() {
        holdingRegistrations = true
    }

    func publish(_ request: DecisionRequest, seq: UInt64) {
        log.append(SyncChange(seq: seq, request: .supported(request), deliveryState: nil,
                              draft: nil))
        let others = current.requests.compactMap { row -> DecisionRequest? in
            guard case let .supported(other) = row,
                  other.identity.requestId != request.identity.requestId else { return nil }
            return other
        }
        current = MeatboxCoreTests.snapshot(others + [request], cursor: seq)
    }

    func holdNextChanges() {
        holdingChanges = true
    }

    func waitForChangeCall(
        _ count: Int, timeout: Duration = .seconds(30),
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        try await waitUntil("\(count) change calls, saw \(changes)", timeout: timeout,
                            sourceLocation: sourceLocation) { changes >= count }
    }

    func failChanges(_ failing: Bool) {
        failingChanges = failing
    }

    func holdNextStatus() {
        holdingStatus = true
    }

    func failStatus() {
        provider = nil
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

    func failRegistrations(_ failing: Bool) {
        failingRegistrations = failing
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

    func snapshot() -> SyncSnapshot {
        snapshots += 1
        return current
    }

    func replacementRequestId(for _: RequestId) -> RequestId? {
        replacement
    }

    func waitForLeases(
        _ count: Int, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        try await waitUntil("\(count) review leases, saw \(leases.count)",
                            sourceLocation: sourceLocation) { leases.count >= count }
    }

    func setActiveReview(_ requestId: RequestId?, ttlSeconds _: Int) {
        leases.append(requestId)
    }

    func registerPush(_ registration: PushRegistration) async throws {
        registrations.append(registration)
        if holdingRegistrations {
            await hold()
        }
        if failingRegistrations {
            throw URLError(.notConnectedToInternet)
        }
    }

    func deletePush(deviceId: DeviceId) async throws {
        deletedDevices.append(deviceId)
        if holdingDeletes {
            await hold()
        }
        if failingDeletes {
            throw URLError(.notConnectedToInternet)
        }
    }

    func notificationStatus() async throws -> PushStatus {
        guard let provider else { throw URLError(.notConnectedToInternet) }
        if holdingStatus {
            holdingStatus = false
            await hold()
        }
        let data = Data("""
        {"pushAvailable":true,"registered":true,"pushEnabled":true,
        "providerStatus":"\(provider)","lastApnsAcceptedAt":"2026-06-10T12:00:00Z"}
        """.utf8)
        return try JSONDecoder().decode(PushStatus.self, from: data)
    }

    func changes(cursor: UInt64) async throws -> SyncPage {
        changes += 1
        let page = SyncPage(cursor: current.cursor, hasMore: false,
                            configVersion: current.configVersion,
                            changes: log.filter { $0.seq > cursor })
        let fails = failingChanges
        if holdingChanges {
            holdingChanges = false
            await hold()
        }
        if fails {
            throw URLError(.notConnectedToInternet)
        }
        return page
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
    var canPresent = true
    var badge: Int?
    var foreground = true
    var allowed = true
    var refreshCalls = 0
    weak var controller: NotificationController?
    func attach(_ controller: NotificationController) {
        self.controller = controller
    }

    var determined = true
    var provisional = false
    private(set) var soundUpgrades = 0
    var prompts = 0
    private(set) var permissionChecks = 0
    var registrations = 0
    var holdingBadges = false
    private(set) var heldBadge: CheckedContinuation<Void, Never>?

    func register() {
        registrations += 1
    }

    func registered(
        _ count: Int, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        try await waitUntil("\(count) registrations, saw \(registrations)",
                            sourceLocation: sourceLocation) { registrations >= count }
    }

    func releaseBadge() {
        holdingBadges = false
        heldBadge?.resume()
        heldBadge = nil
    }

    func checkedPermission(
        _ count: Int, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        try await waitUntil("\(count) permission checks, saw \(permissionChecks)",
                            sourceLocation: sourceLocation) { permissionChecks >= count }
    }

    func permission(request: Bool) -> NotificationPermission {
        permissionChecks += 1
        if request {
            prompts += 1
            determined = true
        }
        guard determined else { return .undetermined }
        if provisional {
            return .provisional
        }
        return allowed ? .authorized : .denied
    }

    func upgradeSoundAuthorization() -> Bool {
        soundUpgrades += 1
        return true
    }

    func setBadge(_ count: Int) async {
        badge = count
        if holdingBadges {
            await withCheckedContinuation { heldBadge = $0 }
        }
    }

    func delivered() -> [String: NotificationEvent] {
        events
    }

    func remove(_ identifiers: [String]) {
        for identifier in identifiers {
            events[identifier] = nil
        }
    }

    func present(_ alert: NotificationAlert) -> Bool {
        guard canPresent else { return false }
        alerts.append(alert)
        return true
    }
}

@MainActor
final class LiveTransport: LiveSyncTransport {
    var drops = 0
    var polls: [ContinuousClock.Instant] = []
    var seen: [UInt64] = []
    var connections: [String] = []
    var acknowledgements: [UInt64] = []
    var released: [String] = []
    var cancelled = false
    var onHandled: (() -> Void)?
    let publications = AsyncStream.makeStream(of: [LivePublication].self)

    func waitForPublications(
        connectionId: String, cursor _: UInt64, seenSeq: UInt64, configVersion _: UInt64?,
        waitSeconds: Int
    ) async throws -> [LivePublication]? {
        #expect(waitSeconds == 25)
        polls.append(.now)
        seen.append(seenSeq)
        connections.append(connectionId)
        if polls.count <= drops {
            throw URLError(.networkConnectionLost)
        }
        for await events in publications.stream {
            return events
        }
        cancelled = Task.isCancelled
        throw CancellationError()
    }

    func handled(eventSeqs: [UInt64]) {
        onHandled?()
        acknowledgements.append(contentsOf: eventSeqs)
    }

    func releaseLiveSync(connectionId: String) {
        released.append(connectionId)
    }

    func waitForPoll(
        _ number: Int, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        try await waitUntil("\(number) polls, saw \(polls.count)",
                            sourceLocation: sourceLocation) { polls.count >= number }
    }

    func waitForHandled(
        _ number: Int, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        try await waitUntil("\(number) acknowledgements, saw \(acknowledgements.count)",
                            sourceLocation: sourceLocation) { acknowledgements.count >= number }
    }
}

func publication(
    _ event: NotificationEvent, owner: String = "app", remaining: Int? = nil
) throws -> LivePublication {
    var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(event))
        as? [String: Any] ?? [:]
    fields["owner"] = owner
    fields["remainingMs"] = remaining
    return try JSONDecoder().decode(LivePublication.self,
                                    from: JSONSerialization.data(withJSONObject: fields))
}
