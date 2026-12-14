import Foundation

public enum InteractionKind: String, Sendable, CaseIterable {
    case choice, response, artifact, permission, subset, rank, rate, buildCheck, unknown

    public init(_ interaction: InteractionSpec) {
        switch interaction {
        case .choice: self = .choice
        case .response: self = .response
        case .artifact: self = .artifact
        case .permission: self = .permission
        case .subset: self = .subset
        case .rank: self = .rank
        case .rate: self = .rate
        case .buildCheck: self = .buildCheck
        case .unknown: self = .unknown
        }
    }
}

public extension DecisionRequest {
    var blinded: Bool {
        switch interaction {
        case let .rank(spec): spec.blind
        case let .rate(spec): spec.blind
        default: false
        }
    }
}

public enum InboxSection: Sendable, CaseIterable {
    case needsYou, waiting, forReference, outcomes
}

public enum InboxGroup: Sendable, CaseIterable {
    case open, answered, history, reference
}

public enum ActionableCountDisplay: Equatable, Sendable {
    case unknownUnavailable
    case stale(lastKnown: Int)
    case live(Int)
}

public struct InboxFilter: Equatable, Sendable {
    public var project: ProjectId?
    public var kind: InteractionKind?
    public var group: InboxGroup?
    public var search = ""

    public init() {}

    func includes(_ row: PendingDecisionSummary) -> Bool {
        guard project == nil || project == row.projectId, kind == nil || kind == row.kind,
              group == nil || group == row.group else { return false }
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || row.searchFields.contains {
            $0.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }
}

public struct InboxProjection: Equatable, Sendable {
    public let rows: [PendingDecisionSummary]
    public let globalActionableCount: ActionableCountDisplay

    public subscript(_ section: InboxSection) -> [PendingDecisionSummary] {
        rows.filter { $0.section == section }
    }
}

public enum InboxOrdering {
    public static func project(
        _ cache: InboxCache,
        freshness: SyncFreshness,
        filter: InboxFilter = InboxFilter(),
        now: Date = Date(),
        unsynced: Set<RequestId> = []
    ) -> InboxProjection {
        let pending = Set(cache.journal.map(\.requestId))
        let all = cache.requests.values.filter { $0.revision.state != .staged }.map { request in
            let id = request.identity.requestId
            let muted = cache.muted.contains(request.identity.projectId)
            let snoozed = (cache.snoozed[id] ?? .distantPast) > now
            let row = PendingDecisionSummary(request, deliveries: cache.deliveries,
                                             now: now, pending: pending.contains(id),
                                             unsynced: unsynced.contains(id))
            return (row, muted || snoozed)
        }
        let count = all.filter { $0.0.actionable && !$0.1 }.count
        let display: ActionableCountDisplay = switch freshness {
        case .unavailable: .unknownUnavailable
        case .stale: .stale(lastKnown: count)
        case .live: .live(count)
        }
        let rows = all.map(\.0).filter(filter.includes).sorted {
            if $0.updatedAt != $1.updatedAt {
                return $0.updatedAt > $1.updatedAt
            }
            if $0.receivedAt != $1.receivedAt {
                return $0.receivedAt > $1.receivedAt
            }
            return $0.id.stringValue.utf8.lexicographicallyPrecedes($1.id.stringValue.utf8)
        }
        return InboxProjection(rows: rows, globalActionableCount: display)
    }
}

public struct HitTargetStabilityBuffer: Sendable {
    public private(set) var rows: [PendingDecisionSummary] = []
    private var incoming: [PendingDecisionSummary]?

    public init() {}

    public var updateCount: Int {
        guard let incoming else { return 0 }
        let old = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let removed = Set(old.keys).subtracting(incoming.map(\.id))
        return removed.count + incoming.filter { $0 != old[$0.id] }.count
    }

    public mutating func update(_ next: [PendingDecisionSummary], holding: Bool) {
        if holding {
            incoming = next
        } else {
            rows = next
            incoming = nil
        }
    }

    public mutating func applyUpdates() {
        if let incoming {
            rows = incoming
        }
        incoming = nil
    }
}
