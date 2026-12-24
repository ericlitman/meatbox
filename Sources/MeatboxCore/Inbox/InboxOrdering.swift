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
        nextInboxDeadline()
    }

    func nextInboxDeadline(now: Date = Date()) -> Date? {
        let projection = InboxOrdering.project(self, freshness: .live, now: now)
        let recent = InboxOrdering.recentAnswered(projection, cache: self, now: now)
        let boundaries = recent.visible.map(\.historyDeadline)
        let expiries = requests.values.compactMap { $0.revision.expiresAt?.date }
        return (boundaries + expiries + snoozed.values).filter { $0 > now }.min()
    }
}

public struct RecentAnsweredHistory: Equatable, Sendable {
    public let visible: [PendingDecisionSummary]
    public let totalCount: Int
    public let hiddenCount: Int
}

extension PendingDecisionSummary {
    var historyDeadline: Date {
        settledAt.date.addingTimeInterval(InboxOrdering.recentAnsweredAge)
    }
}

public enum InboxOrdering {
    public static let recentAnsweredLimit = 25
    public static let recentAnsweredAge: TimeInterval = 30 * 86400

    public static func recentAnswered(
        _ projection: InboxProjection, cache: InboxCache, now: Date = Date()
    ) -> RecentAnsweredHistory {
        let all = projection[.answered]
        let syncing = all.filter { $0.settledIdentity == nil }
        let hidden = cache.hiddenAnswered
        let receipts = all.filter { $0.settledIdentity != nil && $0.historyDeadline > now }
            .sorted { precedes($0, $1, by: \.settledAt) }
            .prefix(recentAnsweredLimit)
            .filter { $0.settledIdentity.map(hidden.contains) != true }
        let visible = syncing + receipts
        return RecentAnsweredHistory(visible: visible, totalCount: all.count,
                                     hiddenCount: all.count - visible.count)
    }

    private static func precedes(
        _ lhs: PendingDecisionSummary, _ rhs: PendingDecisionSummary,
        by time: KeyPath<PendingDecisionSummary, Timestamp>
    ) -> Bool {
        if lhs[keyPath: time] != rhs[keyPath: time] {
            return lhs[keyPath: time] > rhs[keyPath: time]
        }
        if lhs.receivedAt != rhs.receivedAt {
            return lhs.receivedAt > rhs.receivedAt
        }
        return lhs.id.stringValue.utf8.lexicographicallyPrecedes(rhs.id.stringValue.utf8)
    }

    public static func position(
        of held: PendingDecisionSummary?, in rows: [PendingDecisionSummary]
    ) -> Int? {
        guard let last = rows.indices.last else { return nil }
        guard let held else { return 0 }
        return rows.firstIndex { $0.id == held.id }
            ?? rows.firstIndex { precedes(held, $0, by: \.updatedAt) } ?? last
    }

    public static func project(
        _ cache: InboxCache,
        freshness: SyncFreshness,
        filter: InboxFilter = InboxFilter(),
        now: Date = Date(),
        draftNotices: [RequestId: DraftNotice] = [:]
    ) -> InboxProjection {
        let pending = Dictionary(cache.journal.map { ($0.requestId, $0.operation) },
                                 uniquingKeysWith: { first, _ in first })
        let all = cache.requests.values.filter { $0.revision.state != .staged }.map { request in
            let id = request.identity.requestId
            return PendingDecisionSummary(request, cache: cache, now: now, pending: pending[id],
                                          draftNotice: draftNotices[id])
        }
        let count = all.filter(\.counted).count
        let display: ActionableCountDisplay = switch freshness {
        case .unavailable: .unknownUnavailable
        case .stale: .stale(lastKnown: count)
        case .live: .live(count)
        }
        let rows = all.filter(filter.includes).sorted {
            precedes($0, $1, by: \.updatedAt)
        }
        return InboxProjection(rows: rows, globalActionableCount: display)
    }
}

public struct HitTargetStabilityBuffer<Shown> {
    public private(set) var rows: [PendingDecisionSummary] = []
    public private(set) var shown: Shown
    private var incoming: (rows: [PendingDecisionSummary], shown: Shown)?

    public var holding = false {
        didSet {
            if !holding, let incoming {
                show(incoming.rows, shown: incoming.shown)
            }
        }
    }

    public init(_ shown: Shown) {
        self.shown = shown
    }

    public mutating func update(_ next: [PendingDecisionSummary], shown nextShown: Shown) {
        if holding {
            incoming = (next, nextShown)
        } else {
            show(next, shown: nextShown)
        }
    }

    public mutating func show(_ next: [PendingDecisionSummary], shown nextShown: Shown) {
        rows = next
        shown = nextShown
        incoming = nil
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
}

extension HitTargetStabilityBuffer: Sendable where Shown: Sendable {}
