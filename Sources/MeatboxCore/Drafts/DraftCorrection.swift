import Foundation

public extension DraftDocument {
    mutating func seed(_ answer: AnswerPayload, for request: DecisionRequest) {
        switch (answer, request.interaction) {
        case let (.choice(value), .choice):
            selectedChoiceId = value.selectedChoiceId
            replyAttachments = value.attachments ?? []
            replyText = value.note ?? value.customResponse
            scopeExtensions = value.scopes
            setVisualDraft(VisualDraft(value))
        case let (.response(value), .response):
            replyAttachments = value.attachments ?? []
            replyText = value.text
        case let (.subset(value), .subset):
            scopeExtensions = value.selectedItemIds
        case let (.rank(value), .rank(spec)):
            seed(value.result, spec: spec)
            record(value.itemNotes ?? [])
        case let (.rate(value), .rate(spec)):
            seed(value.result, spec: spec)
            record(value.itemNotes ?? [])
        case let (.buildCheck(value), .buildCheck):
            seed(value)
        default: break
        }
    }
}

public extension VisualDraft {
    init(_ answer: ChoiceAnswer) {
        self.init(selectedChoiceId: answer.selectedChoiceId,
                  customResponse: "", scopes: answer.scopes,
                  pins: answer.pins ?? [], candidateNotes: answer.candidateNotes ?? [],
                  flaggedPairIds: answer.flaggedPairIds ?? [])
    }
}

private extension DraftDocument {
    mutating func seed(_ result: RankingResult, spec: RankSpec) {
        let rankings: [Ranking]
        switch result {
        case let .complete(value): rankings = value.rankings
        case let .earlyStop(value):
            rankings = value.observations
            setStudyFeedback(value.feedback)
        }
        for ranking in rankings {
            guard let set = spec.sets.first(where: { $0.id == ranking.setId }) else { continue }
            var entry = BlindStudyEngine.SetEntry()
            switch ranking.preference {
            case let .ordered(order): entry.picks = picks(for: order.variantIds)
            case .noPreference, .broken: entry.exception = ranking.preference
            }
            edit(set.id, digest: set.draftDigest) { $0.encode(entry) }
        }
    }

    mutating func seed(_ result: RatingResult, spec: RateSpec) {
        let ratings: [Rating]
        switch result {
        case let .complete(value): ratings = value.ratings
        case let .earlyStop(value):
            ratings = value.observations
            setStudyFeedback(value.feedback)
        }
        for rating in ratings {
            guard let item = spec.items.first(where: { $0.id == rating.itemId }) else { continue }
            let verdict: MediaReviewEngine.Verdict = switch rating.evaluation {
            case let .rated(score): .rated(score)
            case .skippedNegative: .skippedNegative
            case let .broken(broken): .broken(broken.reason)
            }
            reviewing(item) { $0.verdict = verdict }
        }
    }

    mutating func record(_ notes: [MediaItemNote]) {
        for note in notes {
            edit(note.itemId, digest: note.attachmentDigest) { fields in
                var review = fields.ratingDraft.flatMap {
                    try? JSONDecoder().decode(ItemReview.self, from: Data($0.utf8))
                } ?? ItemReview()
                review.notes.append(note)
                fields.encode(review)
            }
        }
    }

    mutating func seed(_ answer: BuildAnswer) {
        observedBuild = answer.observedBuild
        let key = DeviceCheckEngine.digest(answer.observedBuild)
        for check in answer.checks {
            let entry = DeviceCheckEngine.CheckEntry(
                build: answer.observedBuild, status: check.result,
                attachmentId: check.attachmentIds.first,
                carriedAttachmentIds: Array(check.attachmentIds.dropFirst())
            )
            edit(check.id, digest: key) { fields in
                fields.note = check.note
                fields.encode(entry)
            }
        }
    }
}

private func picks(for order: [String]) -> [String] {
    guard order.count > 2, let last = order.last else { return Array(order.prefix(1)) }
    return [order[0], last] + order[1 ..< order.count - 2]
}
