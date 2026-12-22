import Foundation
@testable import MeatboxCore

actor PushFixture: PushInboxTransport {
    nonisolated let accountId: AccountId?
    var current: SyncSnapshot
    var replacement: RequestId?
    private(set) var refreshes = 0
    private(set) var leases: [RequestId?] = []
    private(set) var registrations: [PushRegistration] = []
    private(set) var deletedDevices: [DeviceId] = []
    private var holdingRegistrations = false
    private var holdingSnapshot = false
    private(set) var holdingStatus = false
    private var holdingDeletes = false
    private var failingDeletes = false
    private var failingRegistrations = false
    private var provider: String? = "configured"
    private var held: [CheckedContinuation<Void, Never>] = []
    private var deleteWaiters: [CheckedContinuation<Void, Never>] = []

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

    func deleted(_ count: Int) async {
        while deletes < count {
            await withCheckedContinuation { deleteWaiters.append($0) }
        }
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
        for waiter in deleteWaiters {
            waiter.resume()
        }
        deleteWaiters = []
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
    var foreground = true
    var allowed = true
    func attach(_: NotificationController) {}
    var determined = true
    var prompts = 0
    var registrations = 0
    var holdingBadges = false
    private(set) var heldBadge: CheckedContinuation<Void, Never>?
    private var registrationWaiters: [CheckedContinuation<Void, Never>] = []

    func register() {
        registrations += 1
        for waiter in registrationWaiters {
            waiter.resume()
        }
        registrationWaiters = []
    }

    func registered(_ count: Int) async {
        while registrations < count {
            await withCheckedContinuation { registrationWaiters.append($0) }
        }
    }

    func releaseBadge() {
        holdingBadges = false
        heldBadge?.resume()
        heldBadge = nil
    }

    func permission(request: Bool) -> NotificationPermission {
        if request {
            prompts += 1
            determined = true
        }
        guard determined else { return .undetermined }
        return allowed ? .authorized : .denied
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

    func present(_ alert: NotificationAlert) {
        alerts.append(alert)
    }
}
