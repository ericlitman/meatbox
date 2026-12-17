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

public enum InboxSection: String, Sendable, CaseIterable {
    case toAnswer = "To answer"
    case answered = "Answered"
    case reference = "Reference"
}

public enum ActionableCountDisplay: Equatable, Sendable {
    case unknownUnavailable
    case stale(lastKnown: Int)
    case live(Int)
}

public struct InboxFilter: Equatable, Sendable {
    public var project: ProjectId?
    public var kind: InteractionKind?
    public var section: InboxSection?
    public var search = ""

    public init() {}

    public func includes(_ envelope: UnsupportedEnvelope) -> Bool {
        guard section == nil || section == .reference,
              envelope.raw["revision"]?["state"]?.string != "staged",
              project == nil || envelope.raw["identity"]?["projectId"]?.string == project?
              .stringValue
        else { return false }
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || [envelope.title, envelope.summary].contains {
            $0?.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    func includes(_ row: PendingDecisionSummary) -> Bool {
        guard project == nil || project == row.projectId, kind == nil || kind == row.kind,
              section == nil || section == row.section else { return false }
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

public extension InboxCache {
    var nextInboxDeadline: Date? {
        let now = Date()
        let expiries = requests.values.compactMap { $0.revision.expiresAt?.date }
        return (expiries + snoozed.values).filter { $0 > now }.min()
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
        let pending = Dictionary(cache.journal.map { ($0.requestId, $0.operation) },
                                 uniquingKeysWith: { first, _ in first })
        let all = cache.requests.values.filter { $0.revision.state != .staged }.map { request in
            let id = request.identity.requestId
            return PendingDecisionSummary(request, cache: cache, now: now, pending: pending[id],
                                          unsynced: unsynced.contains(id))
        }
        let count = all.filter(\.counted).count
        let display: ActionableCountDisplay = switch freshness {
        case .unavailable: .unknownUnavailable
        case .stale: .stale(lastKnown: count)
        case .live: .live(count)
        }
        let rows = all.filter(filter.includes).sorted {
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

    public var visibleRows: [PendingDecisionSummary] {
        InboxSection.allCases.flatMap { section in rows.filter { $0.section == section } }
    }

    public func neighbor(of id: RequestId?, down: Bool) -> PendingDecisionSummary? {
        let ordered = visibleRows
        guard let index = ordered.firstIndex(where: { $0.id == id }) else {
            return down ? ordered.first : ordered.last
        }
        return ordered[min(max(index + (down ? 1 : -1), 0), ordered.count - 1)]
    }

    public mutating func applyUpdates() {
        if let incoming {
            rows = incoming
        }
        incoming = nil
    }
}
