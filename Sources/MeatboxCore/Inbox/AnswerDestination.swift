public enum AnswerDestination: Equatable, Sendable {
    case receipt
    case request(RequestId)
    case inbox
}

public extension InboxProjection {
    func destination(
        afterAnswering id: RequestId, correcting: Bool, from earlier: InboxProjection
    ) -> AnswerDestination {
        guard !correcting else { return .receipt }
        let remaining = self[.toAnswer].filter { $0.id != id }
        guard let first = remaining.first else { return .inbox }
        let open = Set(remaining.map(\.id))
        let prior = earlier[.toAnswer]
        if let index = prior.firstIndex(where: { $0.id == id }) {
            let after = prior.dropFirst(index + 1)
            if let next = after.first(where: { open.contains($0.id) }) {
                return .request(next.id)
            }
        }
        return .request(first.id)
    }
}

public enum MacAnswerNavigation: Equatable, Sendable {
    case attachedReview(RequestId)
    case detachedReview(RequestId)
    case attachedInbox
    case detachedInbox
}

public extension AnswerDestination {
    func navigation(
        answered: RequestId, showing selection: RequestId?, sameInbox: Bool,
        detached: Bool, focused: Bool
    ) -> MacAnswerNavigation? {
        guard sameInbox, selection == answered, detached || focused else { return nil }
        switch self {
        case .receipt: return nil
        case let .request(next): return detached ? .detachedReview(next) : .attachedReview(next)
        case .inbox: return detached ? .detachedInbox : .attachedInbox
        }
    }
}
