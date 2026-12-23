import Foundation

public struct NotificationAlert: Equatable, Sendable {
    public let event: NotificationEvent
    public let title: String
    public let body: String
    public let sound: Bool
}

public struct NotificationPolicyEngine: Sendable {
    private var latest: [AccountId: [RequestId: NotificationEvent]] = [:]
    private var seenAlertKeys: Set<String> = []

    public init() {}

    @discardableResult
    public mutating func observe(_ event: NotificationEvent) -> Bool {
        guard seenAlertKeys.insert(event.alertKey).inserted else { return false }
        if let previous = latest[event.accountId]?[event.requestId] {
            guard previous.revision <= event.revision, previous.eventSeq < event.eventSeq,
                  previous.revision < event.revision || previous.updatedAt < event.updatedAt
            else { return false }
        }
        latest[event.accountId, default: [:]][event.requestId] = event
        return true
    }

    mutating func presentationFailed(_ event: NotificationEvent) {
        if latest[event.accountId]?[event.requestId] == event {
            latest[event.accountId]?[event.requestId] = nil
            seenAlertKeys.remove(event.alertKey)
        }
    }

    public mutating func alert(
        for event: NotificationEvent, activeAccountId: AccountId, cache: InboxCache,
        state: NotificationState, now: Date = Date()
    ) -> NotificationAlert? {
        guard state.registration != .removalPending,
              state.permission == .authorized || state.permission == .provisional,
              let copy = Self.alertCopy(for: event, activeAccountId: activeAccountId, cache: cache,
                                        allowArtifacts: !state.quietArtifactsMuted, now: now)
        else { return nil }
        if let review = state.review, review.requestId == event.requestId, review.expiresAt > now {
            return nil
        }
        guard observe(event) else { return nil }
        return NotificationAlert(event: event, title: copy.title, body: copy.body,
                                 sound: state.soundsEnabled)
    }

    static func alertCopy(
        for event: NotificationEvent, activeAccountId: AccountId, cache: InboxCache,
        allowArtifacts: Bool, now: Date
    ) -> (title: String, body: String)? {
        guard event.accountId == activeAccountId,
              let request = cache.requests[event.requestId],
              request.authority.recipientId == activeAccountId,
              request.revision.revision == event.revision,
              request.revision.updatedAt == event.updatedAt,
              let cursor = cache.cursor, cursor >= event.eventSeq,
              eligible(request, allowArtifacts: allowArtifacts),
              !cache.muted.contains(request.identity.projectId),
              (cache.snoozed[event.requestId] ?? .distantPast) <= now,
              (request.revision.expiresAt?.date ?? .distantFuture) > now,
              !cache.journal.contains(where: { $0.requestId == event.requestId })
        else { return nil }
        return request.presentation.notificationCopy(artifact: request.revision.state == .reference)
    }

    private static func eligible(_ request: DecisionRequest, allowArtifacts: Bool) -> Bool {
        switch (request.revision.state, InteractionKind(request.interaction)) {
        case (.reference, .artifact): allowArtifacts
        case (.open, .artifact): false
        case (.open, _): ContractCompatibility.checkWriteSupport(request).isEmpty
        default: false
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

private let alertTextLimit = 160

extension Presentation {
    func notificationCopy(artifact: Bool) -> (title: String, body: String) {
        func normalized(_ text: String?) -> String? {
            let words = text?.unicodeScalars.split(whereSeparator: { $0.properties.isWhitespace })
            guard let words, !words.isEmpty else { return nil }
            return words.map(String.init).joined(separator: " ")
        }

        func clipped(_ text: String) -> String {
            let scalars = text.unicodeScalars
            guard scalars.count > alertTextLimit else { return text }
            let prefix = scalars.prefix(alertTextLimit - 1)
            return String(prefix.last == " " ? prefix.dropLast() : prefix) + "…"
        }

        let project = normalized(projectDisplay) ?? "Meatbox"
        let subject = normalized(question) ?? normalized(title)
        let detail = normalized(lead) ?? normalized(summary)
        var body = subject ?? ""
        if let detail, !body.utf8.elementsEqual(detail.utf8) {
            body = body.isEmpty ? detail : body + " " + detail
        }
        if body.isEmpty {
            body = artifact ? "New update ready" : "New decision waiting"
        }
        return (clipped(project), clipped(body))
    }
}
