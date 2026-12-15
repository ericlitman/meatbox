import Foundation

public enum NotificationRoute: Equatable, Sendable {
    case review(RequestId, revision: UInt32)
    case receipt(RequestId, revision: UInt32)
    case unavailable(Reason)

    public enum Reason: Equatable, Sendable {
        case wrongAccount, refreshFailed, cancelled, expired, noLongerActive
    }
}

public enum NotificationRouteResolver {
    @MainActor
    public static func resolve(
        _ event: NotificationEvent, transport: any PushInboxTransport,
        activeAccountId: () -> AccountId?, now: () -> Date = Date.init
    ) async -> NotificationRoute {
        guard event.accountId == activeAccountId(), transport.accountId == event.accountId
        else { return .unavailable(.wrongAccount) }
        do {
            let snapshot = try await transport.snapshot()
            guard event.accountId == activeAccountId() else { return .unavailable(.wrongAccount) }
            guard snapshot.cursor >= event.eventSeq else { return .unavailable(.refreshFailed) }
            var cache = InboxCache()
            try cache.reset(snapshot, account: event.accountId)
            guard let request = cache.requests[event.requestId],
                  request.revision.state != .staged else { return .unavailable(.noLongerActive) }
            guard request.revision.revision >= event.revision else {
                return .unavailable(.refreshFailed)
            }
            let detail = RequestDetailPresentation(request, cache: cache, now: now())
            let revision = request.revision.revision
            return detail.status.editable
                ? .review(event.requestId, revision: revision)
                : .receipt(event.requestId, revision: revision)
        } catch {
            return .unavailable(.refreshFailed)
        }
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
        case let .receipt(id, revision)
            where (cache.requests[id]?.revision.revision ?? 0) < revision:
            .unavailable(.refreshFailed)
        case let .receipt(id, _):
            if let request = cache.requests[id], request.revision.state != .staged {
                RequestDetailPresentation(request, cache: cache).status.editable
                    ? .unavailable(.refreshFailed) : self
            } else {
                .unavailable(.refreshFailed)
            }
        default: self
        }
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
