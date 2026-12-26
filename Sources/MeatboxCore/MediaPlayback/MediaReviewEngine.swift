import Foundation

public struct MediaReviewEngine: Equatable, Sendable {
    public enum Verdict: Codable, Equatable, Sendable {
        case unrated
        case rated(Score)
        case skippedNegative
        case broken(String)

        func evaluation() -> Evaluation? {
            switch self {
            case .unrated: nil
            case let .rated(score): .rated(score)
            case .skippedNegative: .skippedNegative
            case let .broken(reason): .broken(BrokenItem(reason: reason))
            }
        }
    }

    public let spec: RateSpec
    public private(set) var document: DraftDocument

    public init(spec: RateSpec, document: DraftDocument) {
        self.spec = spec
        self.document = document
    }

    public var feedback: String {
        document.studyFeedback
    }

    public func verdict(for item: StudyItem) -> Verdict {
        document.review(of: item).verdict ?? .unrated
    }

    public mutating func evaluate(_ item: StudyItem, as verdict: Verdict) {
        guard spec.items.contains(item) else { return }
        if let evaluation = verdict.evaluation() {
            switch evaluation {
            case let .rated(score):
                guard spec.scale.contains(where: { $0.id == score.valueId }) else { return }
            case .skippedNegative:
                guard spec.allowNegativeSkip else { return }
            case let .broken(item):
                guard spec.permittedExceptions.contains("broken"),
                      item.reason.hasText else { return }
            }
        }
        document.reviewing(item) { $0.verdict = verdict == .unrated ? nil : verdict }
    }

    public mutating func rate(_ item: StudyItem, value: ScaleValue) {
        evaluate(item, as: .rated(Score(valueId: value.id)))
    }

    public mutating func setFeedback(_ text: String) {
        document.setStudyFeedback(text)
    }

    public func answer(earlyStop feedback: String? = nil) -> RateAnswer? {
        let ratings = spec.items.compactMap { item in
            verdict(for: item).evaluation().map { Rating(itemId: item.id, evaluation: $0) }
        }
        let result: RatingResult = if let feedback {
            .earlyStop(PartialRatings(feedback: feedback, observations: ratings))
        } else {
            .complete(Ratings(ratings: ratings))
        }
        guard spec.accepts(result) else { return nil }
        return RateAnswer(result: result, itemNotes: document.notes(for: spec.items))
    }
}

struct ItemReview: Codable, Equatable {
    var verdict: MediaReviewEngine.Verdict?
    var notes: [MediaItemNote] = []
}

public extension DraftDocument {
    func notes(for items: [StudyItem]) -> [MediaItemNote] {
        var seen: [StudyItem] = []
        return items.flatMap { item -> [MediaItemNote] in
            guard !seen.contains(where: {
                $0.id.utf8.elementsEqual(item.id.utf8)
                    && $0.attachmentDigest == item.attachmentDigest
            }) else { return [] }
            seen.append(item)
            return review(of: item).notes
        }
    }

    func playheadMs(for item: StudyItem) -> Int64 {
        self.item(item.id, digest: item.attachmentDigest)?.playheadMs.map { Int64($0.value) } ?? 0
    }

    mutating func addNote(_ text: String, at anchor: PlayheadAnchor) {
        guard text.hasText else { return }
        record([MediaItemNote(
            itemId: anchor.itemId, attachmentDigest: anchor.attachmentDigest,
            playheadMs: anchor.playheadMs, point: anchor.point, text: text
        )])
    }

    mutating func remember(playheadMs: Int64, for item: StudyItem) {
        edit(item.id, digest: item.attachmentDigest) {
            $0.playheadMs = MediaCount(milliseconds: playheadMs)
        }
    }
}

extension DraftDocument {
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

    func review(of item: StudyItem) -> ItemReview {
        payload(ItemReview.self, item: item.id, digest: item.attachmentDigest) ?? ItemReview()
    }

    mutating func reviewing(_ item: StudyItem, _ change: (inout ItemReview) -> Void) {
        var review = review(of: item)
        change(&review)
        edit(item.id, digest: item.attachmentDigest) { $0.encode(review) }
    }
}
