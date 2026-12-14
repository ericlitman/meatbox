import Foundation

public struct ProjectMark: Equatable, Sendable {
    public let name: String
    public let initials: String
    public let paletteIndex: Int

    public init(id: ProjectId, name: String, initials: String? = nil, paletteIndex: Int? = nil) {
        self.name = name
        let words = name.split(whereSeparator: \.isWhitespace)
        self
            .initials = String((initials ?? String(words.compactMap(\.first)).uppercased())
                .prefix(2))
        let hash = id.stringValue.utf8.reduce(UInt64(14_695_981_039_346_656_037)) {
            ($0 ^ UInt64($1)) &* 1_099_511_628_211
        }
        self.paletteIndex = paletteIndex ?? Int(hash % 8)
    }
}

public enum WaitingStatus: String, Sendable {
    case reply = "Waiting for reply"
    case agent = "Answer saved, waiting for agent"
    case pending = "Pending sync"
}

public enum RowCue: Equatable, Sendable {
    case cap(MoneyAmount)
    case missingEvidence
    case thumbnail(ContentDigest)
    case study(Int)
    case duration(UInt64)
    case waiting(WaitingStatus)
}

public struct PendingDecisionSummary: Identifiable, Equatable, Sendable {
    public let accountId: AccountId
    public let id: RequestId
    public let expectedRevision: UInt32
    public let projectId: ProjectId
    public let project: ProjectMark
    public let title: String
    public let summary: String?
    public let kind: InteractionKind
    public let receivedAt: Timestamp
    public let updatedAt: Timestamp
    public let evidenceAsOf: Timestamp?
    public let group: InboxGroup
    public let waiting: WaitingStatus?
    public let actionable: Bool
    public let unsynced: Bool
    public let cue: RowCue?
    let searchFields: [String]

    public var section: InboxSection {
        if waiting != nil {
            return .waiting
        }
        switch group {
        case .open: return .needsYou
        case .answered, .history: return .outcomes
        case .reference: return .forReference
        }
    }

    init(
        _ request: DecisionRequest,
        deliveries: [EventId: DeliveryState],
        now: Date,
        pending: Bool,
        unsynced: Bool
    ) {
        let copy = request.presentation
        let revision = request.revision
        accountId = request.authority.recipientId
        id = request.identity.requestId
        expectedRevision = revision.revision
        projectId = request.identity.projectId
        project = ProjectMark(id: projectId, name: copy.projectDisplay)
        title = copy.title?.hasText == true ? copy.title ?? copy.question : copy.question
        summary = copy.summary == title ? nil : copy.summary
        kind = InteractionKind(request.interaction)
        receivedAt = revision.receivedAt
        updatedAt = revision.updatedAt
        let attachments = request.blinded ? [] : request.evidence.attachments
        evidenceAsOf = attachments.compactMap(\.asOf).max()
        searchFields = [title, copy.question, copy.projectDisplay, projectId.stringValue,
                        summary ?? ""] + attachments.compactMap(\.label)
        self.unsynced = unsynced
        let expired = revision.expiresAt.map { $0.date <= now } ?? false
        group = Self.group(revision.state, expired: expired)
        waiting = Self.status(request, deliveries: deliveries, pending: pending, group: group)
        actionable = group == .open && waiting == nil && kind != .artifact
            && ContractCompatibility.checkWriteSupport(request).isEmpty
        cue = Self.cue(request, media: attachments, waiting: waiting)
    }

    private static func group(_ state: RequestState, expired: Bool) -> InboxGroup {
        switch state {
        case .answered: .answered
        case .reference, .staged: .reference
        case .open, .waitingForReply: expired ? .history : .open
        default: .history
        }
    }

    private static func status(
        _ request: DecisionRequest,
        deliveries: [EventId: DeliveryState],
        pending: Bool,
        group: InboxGroup
    ) -> WaitingStatus? {
        if pending {
            return .pending
        }
        if group == .open, request.revision.state == .waitingForReply {
            return .reply
        }
        guard case let .answered(record) = request.outcome else { return nil }
        let state = deliveries[record.eventId]
        if state == .saved || state == .transportAccepted {
            return .agent
        }
        return nil
    }

    private static func cue(
        _ request: DecisionRequest,
        media: [Attachment],
        waiting: WaitingStatus?
    ) -> RowCue? {
        if case let .permission(spec) = request.interaction {
            guard ContractCompatibility.permissionIssues(request, spec).isEmpty else { return nil }
            return .cap(spec.totalCap)
        }
        if media.contains(where: {
            if case .missing = $0.availability {
                return true
            }
            return false
        }) {
            return .missingEvidence
        }
        for item in media where item.mediaType.hasPrefix("image/") {
            if case let .present(file) = item.availability {
                return .thumbnail(file.digest)
            }
        }
        if case let .rate(spec) = request.interaction {
            return .study(spec.items.count)
        }
        if case let .rank(spec) = request.interaction {
            return .study(spec.sets.count)
        }
        if let duration = media.first?.durationMs {
            return .duration(duration.value)
        }
        return waiting.map(RowCue.waiting)
    }
}

public extension Timestamp {
    func compact(in zone: TimeZone, relativeTo now: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let formatter = DateFormatter()
        formatter.timeZone = zone
        formatter.setLocalizedDateFormatFromTemplate(
            calendar.isDate(date, inSameDayAs: now) ? "jm" : "MMMd"
        )
        return formatter.string(from: date)
    }
}
