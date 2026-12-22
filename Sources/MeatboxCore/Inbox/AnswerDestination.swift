public enum AnswerDestination: Equatable, Sendable {
    case receipt
    case request(RequestId)
    case inbox
}

public extension InboxProjection {
    func destination(
        afterAnswering id: RequestId,
        correcting: Bool,
        from earlier: InboxProjection,
        unfiltered: InboxProjection,
        earlierUnfiltered: InboxProjection
    ) -> AnswerDestination {
        guard !correcting else { return .receipt }
        if let next = nextCounted(after: id, from: earlier) {
            return .request(next)
        }
        if let next = unfiltered.nextCounted(after: id, from: earlierUnfiltered) {
            return .request(next)
        }
        return .inbox
    }

    private func nextCounted(after id: RequestId, from earlier: InboxProjection) -> RequestId? {
        let remaining = self[.toAnswer].filter { $0.id != id && $0.counted }
        guard let first = remaining.first else { return nil }
        let open = Set(remaining.map(\.id))
        let prior = earlier[.toAnswer]
        if let index = prior.firstIndex(where: { $0.id == id }) {
            let after = prior.dropFirst(index + 1)
            if let next = after.first(where: { open.contains($0.id) }) {
                return next.id
            }
        }
        return first.id
    }
}

public enum MacAnswerNavigation: Equatable, Sendable {
    case attachedReview(RequestId)
    case detachedReview(RequestId)
    case attachedInbox
    case detachedInbox
    case closeAttached
}

public extension AnswerDestination {
    // swiftlint:disable:next function_parameter_count
    func navigation(
        answered: RequestId, showing selection: RequestId?, sameInbox: Bool,
        detached: Bool, focused: Bool, connected: Bool
    ) -> MacAnswerNavigation? {
        guard sameInbox, selection == answered, detached || focused else { return nil }
        switch self {
        case .receipt: return nil
        case let .request(next): return detached ? .detachedReview(next) : .attachedReview(next)
        case .inbox:
            if detached {
                return .detachedInbox
            }
            return connected ? .closeAttached : .attachedInbox
        }
    }
}
