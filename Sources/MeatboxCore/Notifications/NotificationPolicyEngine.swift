import Foundation

public struct NotificationAlert: Equatable, Sendable {
    public let event: NotificationEvent
    public let title = "Meatbox"
    public let body: String?
}

public struct NotificationPolicyEngine: Sendable {
    private var latest: [AccountId: [RequestId: NotificationEvent]] = [:]

    public init() {}

    @discardableResult
    public mutating func observe(_ event: NotificationEvent) -> Bool {
        if let previous = latest[event.accountId]?[event.requestId] {
            guard previous.revision <= event.revision, previous.eventSeq < event.eventSeq,
                  previous.revision < event.revision || previous.updatedAt < event.updatedAt
            else { return false }
        }
        latest[event.accountId, default: [:]][event.requestId] = event
        return true
    }

    public mutating func alert(
        for event: NotificationEvent, activeAccountId: AccountId, cache: InboxCache,
        state: NotificationState, now: Date = Date()
    ) -> NotificationAlert? {
        guard event.accountId == activeAccountId,
              let request = cache.requests[event.requestId],
              request.authority.recipientId == activeAccountId,
              request.revision.revision == event.revision,
              request.revision.updatedAt == event.updatedAt,
              let cursor = cache.cursor, cursor >= event.eventSeq,
              state.enabled, state.registration != .removalPending,
              state.permission == .authorized || state.permission == .provisional,
              let body = Self.genericCopy(for: request, state: state),
              !cache.muted.contains(request.identity.projectId),
              (cache.snoozed[event.requestId] ?? .distantPast) <= now,
              (request.revision.expiresAt?.date ?? .distantFuture) > now,
              !cache.journal.contains(where: { $0.requestId == event.requestId })
        else { return nil }
        if let review = state.review, review.requestId == event.requestId, review.expiresAt > now {
            return nil
        }
        guard observe(event) else { return nil }
        return NotificationAlert(event: event, body: state.previewMode == .generic ? body : nil)
    }

    private static func genericCopy(
        for request: DecisionRequest, state: NotificationState
    ) -> String? {
        switch (request.revision.state, InteractionKind(request.interaction)) {
        case (.reference, .artifact): state.quietArtifactsMuted ? nil : "New update ready"
        case (.open, .artifact): nil
        case (.open, _): ContractCompatibility.checkWriteSupport(request)
            .isEmpty ? "New decision waiting" : nil
        default: nil
        }
    }

    public static func reconciliation(
        cache: InboxCache, freshness: SyncFreshness, accountId: AccountId,
        delivered: [String: NotificationEvent], now: Date = Date()
    ) -> (badge: Int?, remove: [String]) {
        let projection = InboxOrdering.project(cache, freshness: freshness, now: now)
        guard case let .live(count) = projection.globalActionableCount else { return (nil, []) }
        let active = Dictionary(uniqueKeysWithValues: projection.rows.filter {
            $0.actionable || $0.section == .reference
        }.map { ($0.id, $0.expectedRevision) })
        return (count, delivered.compactMap { key, event in
            guard event.accountId == accountId, event.eventSeq <= (cache.cursor ?? 0) else {
                return nil
            }
            return active[event.requestId] == event.revision ? nil : key
        })
    }
}
