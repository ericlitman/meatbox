import Foundation
import NaturalLanguage

public struct RequestDetailPresentation: Sendable {
    public struct Option: Sendable {
        public let id: String
        public let label: String
        public let effect: String
        public let estimate: String?
        public let selected: Bool
        public var recommended = false
    }

    public let status: InboxStatus
    public let original: DecisionRequest?
    public let record: AnswerRecord?
    public let delivery: InboxStatus?
    public let canChange: Bool
    public let heading: String
    public let overview: [String]
    public let context: String?
    public let whatWaits: String?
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
        let copy = verified?.presentation
        overview = verified?.overview ?? []
        context = verified?.backgroundText
        whatWaits = copy?.legacyContext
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
            let question = history.last { $0.reply == nil }?.question
            heading = question?.sendsOnlyMarks == true ? "Your changes" : "Your question"
            facts = question?.summary ?? []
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
            localFacts = attempt.unconfirmedLines(verified)
        } else if let local {
            localFacts = local.answer.lines(for: local.baseRevision == base ? verified : nil)
        } else if case let .askBack(question, _, _) = pending {
            localFacts = question.lines
        } else {
            localFacts = []
        }
    }

    public func replyLines(_ reply: ClarificationReply) -> [String] {
        original?.replyLines(reply) ?? reply.lines(text: reply.text)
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

    public func savedDrafts(
        for request: DecisionRequest, drafts: DraftFileStore
    ) -> [RecoveredDraft] {
        let id = request.identity.requestId
        let current = request.revision.revision
        let unsent = conflict != nil || record?.submission.baseRevision != current
        let saved = unsent ? try? drafts.load(id, revision: current) : nil
        let latest = saved.map { [RecoveredDraft(id: "\(current)", draft: $0.draft, request: nil)] }
        let found = (latest ?? []) +
            ((try? drafts.recovered(id, below: current, saved: saved)) ?? [])
        return found.map { item in
            let base = item.draft.baseRevision
            let labels = item.request ?? [request, original].lazy.compactMap(\.self)
                .first { $0.revision.revision == base }
            return RecoveredDraft(id: item.id, draft: item.draft, request: labels)
        }.filter { !($0.request ?? request).recoveryLines($0.draft).isEmpty }
    }
}

public extension Presentation {
    var legacyContext: String? {
        let displayed = [question, lead, summary, context, ifWrong, toUndo]
        return whatWaits.flatMap { displayed.contains($0) ? nil : $0 }
    }
}

public extension DecisionRequest {
    private var readerCopy: (overview: [String], background: String?) {
        let copy = presentation
        let lead = visibleText(copy.lead).flatMap { $0 == copy.question ? nil : $0 }
        let summary = visibleText(copy.summary).flatMap {
            [copy.question, lead].contains($0) ? nil : $0
        }
        let context = visibleText(copy.context).flatMap {
            [copy.question, lead, summary].contains($0) ? nil : $0
        }
        guard let summary else { return ([lead].compactMap(\.self), context) }
        let sentence = firstSentence(of: summary)
        guard summary.count > 240 || (lead == nil && sentence != nil) else {
            return ([lead, summary].compactMap(\.self), context)
        }
        let background = [summary, context].compactMap(\.self).joined(separator: "\n\n")
        if let lead {
            return ([lead], background)
        }
        let generated: String
        if let sentence, sentence.count <= 140 {
            generated = sentence
        } else {
            let prefix = summary.prefix(141)
            let stop = prefix.lastIndex(where: \.isWhitespace)
                ?? summary.firstIndex(where: \.isWhitespace) ?? summary.endIndex
            generated = String(summary[..<stop]) + (stop == summary.endIndex ? "" : "…")
        }
        return (generated == copy.question ? [] : [generated], background)
    }

    var overview: [String] {
        readerCopy.overview
    }

    var generatedLead: Bool {
        guard let summary = presentation.summary, let first = overview.first else { return false }
        return first != presentation.lead && (first != summary || summary.count > 240)
    }

    var backgroundText: String? {
        readerCopy.background
    }

    private func firstSentence(of text: String) -> String? {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        let first = tokenizer.tokens(for: text.startIndex ..< text.endIndex)
            .first { text[$0].contains(where: \.isLetter) }
        guard let end = first?.upperBound, text[end...].contains(where: { !$0.isWhitespace }) else {
            return nil
        }
        return text[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func visibleText(_ text: String?) -> String? {
        guard authority.kind == .advisoryDecision, let text else { return text }
        let direction = "Choose a direction only."
        let estimate = "Estimates do not authorize spending."
        return [direction, estimate, "\(direction) \(estimate)"].contains(text) ? nil : text
    }
}

private extension ClarificationQuestion {
    var sendsOnlyMarks: Bool {
        text.isBlank && !marks.isEmpty
    }

    var summary: [String] {
        let count = "\(marks.count) \(marks.count == 1 ? "change" : "changes")"
        return (sendsOnlyMarks ? [count] : []) + lines
    }
}

private extension PendingSubmission.Operation {
    var submission: AnswerSubmission? {
        switch self {
        case let .answer(submission): submission
        case let .correct(correction): correction.submission
        case .askBack, .stopWaiting: nil
        }
    }
}

public extension Choice {
    var displayLabel: String {
        switch label {
        case "approve", "reject", "accept", "decline", "cancel", "continue", "retry", "skip",
             "confirm", "deny", "allow", "block", "keep", "discard", "yes", "no":
            label.prefix(1).uppercased() + label.dropFirst()
        default: label
        }
    }

    var displayEffect: String? {
        effect == label || effect == displayLabel ? nil : effect
    }
}

public extension Attachment {
    var isHTML: Bool {
        BlindMetadataSanitizer.mimeType(mediaType) == "text/html"
    }

    var isVisual: Bool {
        let type = BlindMetadataSanitizer.mimeType(mediaType)
        return isHTML || type.hasPrefix("image/") || type.hasPrefix("video/")
    }

    var detailFilename: String? {
        guard isHTML else { return nil }
        return [label, accessibleDescription].compactMap(\.self).first {
            $0.wholeMatch(of: /(?:ui-)?brief-[a-fA-F0-9]+\.html/) != nil
        }
    }

    var displayLabel: String {
        if let label, label != detailFilename {
            return label
        }
        guard let filename = detailFilename else { return accessibleDescription }
        return filename.hasPrefix("ui-") ? "Design preview" : "Brief"
    }

    func visibleLabel(blind: Bool) -> String {
        guard blind else { return displayLabel }
        return isHTML ? "Brief" : "Sample"
    }
}

public extension ChoiceSpec {
    func options(selected: String?) -> [RequestDetailPresentation.Option] {
        orderedChoices.map { choice in
            let terms = choice.nonBindingEstimate.map { estimate in
                [estimate.priceRange, estimate.timeEstimate, estimate.tradeoff].compactMap(\.self)
            } ?? []
            return .init(
                id: choice.id, label: choice.displayLabel,
                effect: choice.displayEffect ?? choice.displayLabel,
                estimate: terms.isEmpty ? nil : terms.joined(separator: " · "),
                selected: choice.id.sameBytes(selected),
                recommended: choice.id.sameBytes(recommendedChoiceId)
            )
        }
    }
}

public extension DecisionRequest {
    internal func hasPublished(_ source: DecisionRequest) -> Bool {
        identity == source.identity && authority.recipientId == source.authority.recipientId
            && source.revision.state != .staged
            && authority.publisherId == source.authority.publisherId
    }

    fileprivate func matches(_ source: DecisionRequest, revision: UInt32) -> Bool {
        hasPublished(source) && source.revision.revision == revision
    }

    func visibleReplyText(_ reply: ClarificationReply) -> String? {
        let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = revision.changeSummary?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || text == summary ? nil : reply.text
    }

    func replyLines(_ reply: ClarificationReply) -> [String] {
        reply.lines(text: visibleReplyText(reply))
    }

    fileprivate func options(for answer: AnswerPayload?) -> [RequestDetailPresentation.Option] {
        switch interaction {
        case let .choice(spec):
            let selected = if case let .choice(value) = answer {
                value.selectedChoiceId
            } else {
                String?.none
            }
            return spec.options(selected: selected)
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
                return .init(id: id, label: $0.paths.joined(separator: "\n"), effect: effect,
                             estimate: nil, selected: ids.contains { id.sameBytes($0) })
            }
        case let .rate(spec):
            return spec.scale.map {
                .init(
                    id: $0.id,
                    label: $0.label,
                    effect: $0.meaning,
                    estimate: nil,
                    selected: false
                )
            }
        default: return []
        }
    }

    internal func canChangeAnswer(at now: Date) -> Bool {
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

    func changesAnswer(_ candidate: AnswerPayload?) -> Bool {
        guard let candidate, let previous = recordedAnswer?.submission.answer else { return false }
        return (try? previous.canonicalBytes()) != (try? candidate.canonicalBytes())
    }

    func replacedAnswer(since base: EventId) -> [String]? {
        guard let record = recordedAnswer, record.eventId != base else { return nil }
        return record.submission.answer.lines(for: self)
    }
}

public extension InboxCache {
    func keepsCorrection(of id: RequestId, from eventId: EventId?) -> Bool {
        guard let eventId, let record = requests[id]?.recordedAnswer else { return false }
        return record.eventId == eventId || conflicts[id] != nil
    }
}
