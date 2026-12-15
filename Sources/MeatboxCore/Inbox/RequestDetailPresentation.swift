import Foundation

public struct RequestDetailPresentation: Sendable {
    public struct Option: Sendable {
        public let label: String
        public let effect: String
        public let estimate: String?
        public let selected: Bool
    }

    public let status: InboxStatus
    public let original: DecisionRequest?
    public let record: AnswerRecord?
    public let delivery: InboxStatus?
    public let canChange: Bool
    public let heading: String
    public let disclosure: String?
    public let conflict: String?
    public let facts: [String]
    public let localFacts: [String]
    public let options: [Option]
    public let history: [Clarification]
    public let baseRevision: UInt32

    public init(
        _ request: DecisionRequest, cache: InboxCache, revision: DecisionRequest? = nil,
        now: Date = Date()
    ) {
        let id = request.identity.requestId
        let pending = cache.journal.first { $0.requestId == id }?.operation
        let record = request.recordedAnswer
        self.record = record
        status = .resolve(request, cache: cache, now: now, pending: pending)
        delivery = record.map { .delivery(cache.deliveries[$0.eventId]) }
        let local = pending?.submission
        let base = record?.submission.baseRevision ?? local?.baseRevision
            ?? request.revision.revision
        baseRevision = base
        let source = request.revision.revision == base ? request : revision
        let verified = source.flatMap { request.matches($0, revision: base) ? $0 : nil }
        original = verified
        disclosure = verified.flatMap(PermissionReviewModel.directionDisclosure)
        conflict = cache.conflicts[id]
        canChange = record != nil && base == request.revision.revision && pending == nil
            && request.canChangeAnswer(at: now)
        let answer = record?.submission.answer
        options = verified?.options(for: answer ?? local?.answer) ?? []
        let history = request.clarifications.filter { $0.question.requestId == id }
        self.history = history
        if let answer {
            heading = "Your answer"
            facts = answer.lines(for: verified)
        } else if status == .reply {
            heading = "Your question"
            facts = history.last(where: { $0.reply == nil }).map { [$0.question.text] } ?? []
        } else if case let .artifact(artifact) = request.interaction {
            heading = "What changed"
            facts = [artifact.whatChanged, artifact.sourceSummary].compactMap(\.self)
        } else if status == .unavailable {
            heading = status.rawValue
            facts = []
        } else {
            heading = "No answer recorded"
            facts = []
        }
        if case let .permission(attempt)? = local?.answer {
            localFacts = attempt.unconfirmedLines
        } else if let local {
            localFacts = local.answer.lines(for: local.baseRevision == base ? verified : nil)
        } else if case let .askBack(question, _, _) = pending {
            localFacts = [question.text]
        } else {
            localFacts = []
        }
    }

    public func loadOriginal(
        for request: DecisionRequest, drafts: DraftFileStore, transport: HTTPInboxTransport?
    ) async throws -> DecisionRequest {
        let id = request.identity.requestId
        guard request.authority.recipientId == drafts.account.accountId else {
            throw InboxError.wrongAccount
        }
        let cached = try? drafts.request(id, revision: baseRevision)
        if let cached, request.matches(cached, revision: baseRevision) {
            return cached
        }
        guard let transport, transport.accountId == request.authority.recipientId else {
            throw InboxError.wrongAccount
        }
        let loaded = try await transport.revision(id, number: baseRevision)
        guard request.matches(loaded, revision: baseRevision) else {
            throw InboxError.invalidAction("Original options unavailable")
        }
        return loaded
    }
}

private extension PendingSubmission.Operation {
    var submission: AnswerSubmission? {
        switch self {
        case let .answer(submission): submission
        case let .correct(correction): correction.submission
        case .askBack: nil
        }
    }
}

extension DecisionRequest {
    fileprivate func matches(_ source: DecisionRequest, revision: UInt32) -> Bool {
        identity == source.identity && authority.recipientId == source.authority.recipientId
            && source.revision.revision == revision && source.revision.state != .staged
            && authority.publisherId == source.authority.publisherId
    }

    fileprivate func options(for answer: AnswerPayload?) -> [RequestDetailPresentation.Option] {
        switch interaction {
        case let .choice(spec):
            let selected = if case let .choice(value) = answer {
                value.selectedChoiceId
            } else {
                String?.none
            }
            return spec.choices.map {
                let terms = $0.nonBindingEstimate.map {
                    [$0.priceRange, $0.timeEstimate, $0.tradeoff].compactMap(\.self)
                } ?? []
                return .init(label: $0.label, effect: $0.effect,
                             estimate: terms.isEmpty ? nil : terms.joined(separator: " · "),
                             selected: $0.id.sameBytes(selected))
            }
        case let .subset(spec):
            let ids = if case let .subset(value) = answer {
                value.selectedItemIds
            } else {
                [String]()
            }
            return spec.items.map {
                let gain = $0.estimatedGain
                let effect = "Estimated gain · \(gain.value.stringValue) \(gain.unit)\n"
                    + "Survives · \($0.survives)\nRecovery · \($0.recovery)"
                let id = $0.id
                return .init(label: $0.paths.joined(separator: "\n"), effect: effect,
                             estimate: nil, selected: ids.contains { id.sameBytes($0) })
            }
        case let .rate(spec):
            return spec.scale.map {
                .init(label: $0.label, effect: $0.meaning, estimate: nil, selected: false)
            }
        default: return []
        }
    }

    func canChangeAnswer(at now: Date) -> Bool {
        guard let submission = recordedAnswer?.submission,
              submission.baseRevision == revision.revision,
              (revision.expiresAt?.date ?? .distantFuture) > now,
              ContractCompatibility.checkWriteSupport(self).isEmpty else { return false }
        switch (interaction, submission.answer) {
        case (.choice, .choice), (.response, .response), (.subset, .subset),
             (.rank, .rank), (.rate, .rate), (.buildCheck, .buildCheck): return true
        default: return false
        }
    }

    public func changesAnswer(_ candidate: AnswerPayload?) -> Bool {
        guard let candidate, let previous = recordedAnswer?.submission.answer else { return false }
        return (try? previous.canonicalBytes()) != (try? candidate.canonicalBytes())
    }

    public func updateTitle(_ answer: AnswerPayload?) -> String {
        guard case let .choice(spec) = interaction, case let .choice(value) = answer,
              let choice = value.selectedChoiceId.flatMap(spec.candidate)
        else { return "Update answer" }
        return "Update answer · \(choice.label)"
    }
}

public extension InboxCache {
    func keepsCorrection(of id: RequestId, from eventId: EventId?) -> Bool {
        guard let eventId, let record = requests[id]?.recordedAnswer else { return false }
        return record.eventId == eventId || conflicts[id] != nil
    }
}
