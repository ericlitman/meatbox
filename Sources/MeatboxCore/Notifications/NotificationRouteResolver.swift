import Foundation

public enum NotificationRoute: Equatable, Sendable {
    case review(RequestId, revision: UInt32)
    case receipt(RequestId)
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
            var current = event.requestId
            var visited = Set<RequestId>()
            while visited.insert(current).inserted, let request = cache.requests[current] {
                let revision = request.revision
                if current == event.requestId, revision.revision < event.revision {
                    return .unavailable(.refreshFailed)
                }
                guard revision.state == .superseded else {
                    return destination(for: request, now: now())
                }
                guard let next = try await transport.replacementRequestId(for: current),
                      cache.requests[next]?.identity.projectId == request.identity.projectId
                else { return .unavailable(.noLongerActive) }
                guard event.accountId == activeAccountId() else {
                    return .unavailable(.wrongAccount)
                }
                current = next
            }
            return .unavailable(.noLongerActive)
        } catch {
            return .unavailable(.refreshFailed)
        }
    }

    private static func destination(for request: DecisionRequest, now: Date) -> NotificationRoute {
        let current = request.identity.requestId
        let revision = request.revision
        switch revision.state {
        case .answered: return .receipt(current)
        case .expired: return .unavailable(.expired)
        case .cancelled, .handledElsewhere: return .unavailable(.cancelled)
        case .open, .reference:
            guard (revision.expiresAt?.date ?? .distantFuture) > now else {
                return .unavailable(.expired)
            }
            return .review(current, revision: revision.revision)
        default: return .unavailable(.noLongerActive)
        }
    }
}

public extension NotificationRoute {
    func confirmed(by cache: InboxCache) -> Self {
        switch self {
        case let .review(id, revision)
            where (cache.requests[id]?.revision.revision ?? 0) < revision:
            .unavailable(.refreshFailed)
        case let .receipt(id) where cache.requests[id]?.revision.state != .answered:
            .unavailable(.refreshFailed)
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
