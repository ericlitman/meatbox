import Foundation

public enum NotificationRoute: Equatable, Sendable {
    case review(RequestId, revision: UInt32)
    case receipt(RequestId, revision: UInt32, state: RequestState)
    case unavailable(Reason)

    public enum Reason: Equatable, Sendable {
        case wrongAccount, refreshFailed, cancelled, expired, noLongerActive
    }
}

extension DecisionRequest {
    func coversVersion(of event: NotificationEvent) -> Bool {
        revision.revision > event.revision ||
            (revision.revision == event.revision && revision.updatedAt >= event.updatedAt)
    }
}

extension InboxCache {
    func coversCursorAndVersion(of event: NotificationEvent) -> Bool {
        guard let cursor, cursor >= event.eventSeq else { return false }
        guard let request = requests[event.requestId] else { return true }
        return request.revision.state != .staged && request.coversVersion(of: event)
    }

    func coveredRequest(for event: NotificationEvent, accountId: AccountId?) -> DecisionRequest? {
        guard event.accountId == accountId, coversCursorAndVersion(of: event),
              let request = requests[event.requestId],
              request.authority.recipientId == event.accountId else { return nil }
        return request
    }
}

public enum NotificationRouteResolver {
    public static func resolve(
        _ event: NotificationEvent, in cache: InboxCache,
        activeAccountId: AccountId?, now: Date = Date()
    ) -> NotificationRoute {
        guard event.accountId == activeAccountId else { return .unavailable(.wrongAccount) }
        guard let cursor = cache.cursor, cursor >= event.eventSeq else {
            return .unavailable(.refreshFailed)
        }
        guard let request = cache.requests[event.requestId],
              request.authority.recipientId == event.accountId,
              request.revision.state != .staged else { return .unavailable(.noLongerActive) }
        guard request.coversVersion(of: event) else { return .unavailable(.refreshFailed) }
        let detail = RequestDetailPresentation(request, cache: cache, now: now)
        let revision = request.revision.revision
        return detail.status.editable
            ? .review(event.requestId, revision: revision)
            : .receipt(event.requestId, revision: revision, state: request.revision.state)
    }

    public static func replacement(
        for source: DecisionRequest, cache: InboxCache, transport: any PushInboxTransport
    ) async throws -> DecisionRequest? {
        let account = source.authority.recipientId
        guard source.revision.state == .superseded, account == transport.accountId,
              cache.requests[source.identity.requestId] == source else { return nil }
        var current = source
        var visited: Set<RequestId> = [source.identity.requestId]
        while current.revision.state == .superseded {
            guard let next = try await transport
                .replacementRequestId(for: current.identity.requestId),
                visited.insert(next).inserted, let request = cache.requests[next],
                request.identity.requestId == next, request.revision.state != .staged,
                request.authority.recipientId == account,
                request.identity.workspaceId == source.identity.workspaceId,
                request.identity.projectId == source.identity.projectId else { return nil }
            current = request
        }
        return current
    }
}

public extension NotificationRoute {
    func confirmed(by cache: InboxCache) -> Self {
        switch self {
        case let .review(id, revision)
            where (cache.requests[id]?.revision.revision ?? 0) < revision:
            .unavailable(.refreshFailed)
        case let .receipt(id, revision, state):
            cache.requests[id]?.confirms(revision: revision, state: state, in: cache) == true
                ? self : .unavailable(.refreshFailed)
        default: self
        }
    }
}

private extension DecisionRequest {
    func confirms(revision: UInt32, state: RequestState, in cache: InboxCache) -> Bool {
        let current = self.revision
        guard current.state != .staged,
              current.revision > revision || current.revision == revision && current.state == state
        else { return false }
        return !RequestDetailPresentation(self, cache: cache).status.editable
    }
}

public extension NotificationRoute.Reason {
    var explanation: String {
        switch self {
        case .wrongAccount: "This notification belongs to another account."
        case .refreshFailed: "Couldn’t refresh this decision. Try again when online."
        case .cancelled: "This decision was cancelled or handled elsewhere."
        case .expired: "This decision expired."
        case .noLongerActive: "This decision is no longer active."
        }
    }
}
