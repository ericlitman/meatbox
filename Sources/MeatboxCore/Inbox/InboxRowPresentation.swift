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

public enum InboxStatus: String, Codable, Sendable {
    case open = "To answer"
    case update = "Update required"
    case conflict = "Not sent · Review changes"
    case reply = "Waiting for reply"
    case agent = "Saved · Waiting for agent"
    case unknown = "Delivery not confirmed"
    case unavailable = "Answer unavailable"
    case pending = "Waiting to sync"
    case correction = "Correction waiting to sync"
    case question = "Question waiting to sync"
    case confirmation = "Checking confirmation"
    case waitingForMac = "Waiting for your Mac"
    case reference = "Reference"
    case received = "Agent received"
    case retired = "Delivery stopped"
    case cancelled = "Cancelled"
    case expired = "Expired"
    case replaced = "Replaced"
    case handled = "Handled elsewhere"

    public var unconfirmedDelivery: (label: String, symbol: String)? {
        self == .unknown ? (rawValue, "questionmark.circle") : nil
    }

    public var section: InboxSection {
        switch self {
        case .open, .update, .conflict: .toAnswer
        case .reference: .reference
        case .reply, .agent, .unknown, .unavailable, .pending, .correction, .question,
             .confirmation, .waitingForMac, .received, .retired, .cancelled, .expired, .replaced,
             .handled:
            .answered
        }
    }

    public var editable: Bool {
        self == .open || self == .conflict
    }

    public var needsRefresh: Bool {
        self == .unknown || self == .unavailable || self == .confirmation
    }

    static func resolve(
        _ request: DecisionRequest, cache: InboxCache, now: Date,
        pending: PendingSubmission.Operation?
    ) -> Self {
        let revision = request.revision
        let key = pending.map { PendingSubmission(operation: $0).key }
        let relayed = key.map(cache.relayed.contains) == true
        if let outcome = outcome(revision, relayed: relayed, now: now) {
            return outcome
        }
        if revision.state == .open, !ContractCompatibility.checkWriteSupport(request).isEmpty {
            return .update
        }
        switch pending {
        case .askBack: return .question
        case .correct: return .correction
        case .answer:
            return InteractionKind(request.interaction) == .permission ? .confirmation : .pending
        case .stopWaiting, nil: break
        }
        if revision.state == .answered {
            guard let record = request.recordedAnswer else { return .unavailable }
            return delivery(cache.deliveries[record.eventId])
        }
        if revision.state == .waitingForReply {
            return .reply
        }
        if revision.state == .reference || InteractionKind(request.interaction) == .artifact {
            return .reference
        }
        return cache.conflicts[request.identity.requestId] == nil ? .open : .conflict
    }

    private static func outcome(_ revision: Revision, relayed: Bool, now: Date) -> Self? {
        switch revision.state {
        case .cancelled: return .cancelled
        case .expired: return .expired
        case .superseded: return .replaced
        case .handledElsewhere: return .handled
        case _ where relayed: return .waitingForMac
        case .open, .waitingForReply:
            if let expiry = revision.expiresAt, expiry.date <= now {
                return .expired
            }
        default: break
        }
        return nil
    }

    static func delivery(_ state: DeliveryState?) -> Self {
        switch state {
        case .saved, .transportAccepted: .agent
        case .acknowledged: .received
        case .retired: .retired
        case nil: .unknown
        }
    }
}

extension DecisionRequest {
    public var recordedAnswer: AnswerRecord? {
        guard revision.state == .answered, case let .answered(record) = outcome,
              record.submission.requestId == identity.requestId else { return nil }
        return record
    }

    var searchableAnswer: [String] {
        guard !blinded, let submission = recordedAnswer?.submission else { return [] }
        switch submission.answer {
        case let .response(answer): return [answer.text]
        case let .choice(answer):
            var text = (answer.candidateNotes ?? []).map(\.text)
            text += (answer.pins ?? []).compactMap(\.note)
            if let note = answer.note {
                text.append(note)
            }
            if let custom = answer.customResponse {
                return text + [custom]
            }
            guard submission.baseRevision == revision.revision,
                  case let .choice(spec) = interaction else { return text }
            let choice = answer.selectedChoiceId.flatMap(spec.candidate)
            return text + [choice?.label].compactMap(\.self)
        case let .buildCheck(answer):
            return [answer.observedBuild] + answer.checks.compactMap(\.note)
        case .rank, .rate:
            guard submission.baseRevision == revision.revision else { return [] }
            return submission.answer.lines(for: self)
        default: return []
        }
    }
}

public enum RowCue: Equatable, Sendable {
    case cap(MoneyAmount)
    case missingEvidence
    case thumbnail(ContentDigest)
    case study(Int)
    case duration(UInt64)
}

public enum SettledReceiptIdentity: Hashable, Codable, Sendable {
    case answered(requestId: RequestId, eventId: EventId)
    case terminal(requestId: RequestId, status: InboxStatus, settledAt: Timestamp)
}

public enum DraftNotice: Equatable, Sendable {
    case unsynced, attachmentsOnly

    public var label: String {
        switch self {
        case .unsynced: "Draft on this device"
        case .attachmentsOnly: "Not sent yet"
        }
    }
}

public struct PendingDecisionSummary: Identifiable, Equatable, Sendable {
    public let identity: Identity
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
    public let expiresAt: Timestamp?
    public let evidenceAsOf: Timestamp?
    public let status: InboxStatus
    public let settledAt: Timestamp
    public let settledIdentity: SettledReceiptIdentity?
    public let muted: Bool
    public let snoozed: Bool
    public let updated: Bool
    public let draftNotice: DraftNotice?
    public let cue: RowCue?
    let searchFields: [String]

    public var actionable: Bool {
        status.editable
    }

    public var counted: Bool {
        actionable && !muted && !snoozed
    }

    public var section: InboxSection {
        status.section
    }

    init(
        _ request: DecisionRequest, cache: InboxCache, now: Date,
        pending: PendingSubmission.Operation?, draftNotice: DraftNotice?
    ) {
        let copy = request.presentation
        let revision = request.revision
        identity = request.identity
        accountId = request.authority.recipientId
        id = request.identity.requestId
        expectedRevision = revision.revision
        projectId = request.identity.projectId
        project = ProjectMark(id: projectId, name: copy.projectDisplay)
        title = copy.title?.hasText == true ? copy.title ?? copy.question : copy.question
        summary = request.blinded || copy.summary == title ? nil : copy.summary
        kind = InteractionKind(request.interaction)
        receivedAt = revision.receivedAt
        updatedAt = revision.updatedAt
        expiresAt = revision.expiresAt
        let attachments = request.blinded ? [] : request.evidence.attachments
        evidenceAsOf = attachments.compactMap(\.asOf).max()
        searchFields = [title, copy.question, copy.projectDisplay, projectId.stringValue,
                        summary ?? ""] + attachments.compactMap(\.label) + request.searchableAnswer
        self.draftNotice = draftNotice
        muted = cache.muted.contains(projectId)
        snoozed = (cache.snoozed[id] ?? .distantPast) > now
        updated = revision.revision > 1 || request.clarifications.contains { $0.reply != nil }
        status = .resolve(request, cache: cache, now: now, pending: pending)
        settledAt = status == .expired ? expiresAt ?? updatedAt : updatedAt
        let syncing: [InboxStatus] = [.pending, .question, .correction, .confirmation,
                                      .waitingForMac]
        if status.section != .answered || syncing.contains(status) {
            settledIdentity = nil
        } else if let answer = request.recordedAnswer {
            settledIdentity = .answered(requestId: id, eventId: answer.eventId)
        } else {
            settledIdentity = .terminal(requestId: id, status: status, settledAt: settledAt)
        }
        cue = Self.cue(request, media: attachments)
    }

    private static func cue(
        _ request: DecisionRequest,
        media: [Attachment]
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
        return nil
    }
}

public extension Timestamp {
    func compact(in zone: TimeZone, relativeTo now: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let formatter = DateFormatter()
        formatter.timeZone = zone
        formatter.setLocalizedDateFormatFromTemplate(
            calendar.isDate(date, inSameDayAs: now) ? "jm" :
                calendar.isDate(date, equalTo: now, toGranularity: .year) ? "MMMd" : "yMMMd"
        )
        return formatter.string(from: date)
    }
}

public extension PendingDecisionSummary {
    func thumbnailMedia(in request: DecisionRequest?) -> PresentMedia? {
        guard case let .thumbnail(digest) = cue, let request, !request.blinded,
              request.revision.revision == expectedRevision else { return nil }
        for item in request.evidence.attachments where item.mediaType.hasPrefix("image/") {
            if case let .present(media) = item.availability, media.digest == digest {
                return media
            }
        }
        return nil
    }
}
