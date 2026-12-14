import Foundation

public struct MediaReviewEngine: Codable, Equatable, Sendable {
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

    private struct Key: Codable, Hashable {
        let id: String
        let digest: ContentDigest
    }

    private struct Review: Codable, Equatable {
        var verdict = Verdict.unrated
        var playheadMs: Int64 = 0
        var notes: [MediaItemNote] = []

        func merged(base: Self, theirs: Self) -> Self {
            Self(verdict: merge(verdict, base: base.verdict, theirs: theirs.verdict),
                 playheadMs: merge(playheadMs, base: base.playheadMs, theirs: theirs.playheadMs),
                 notes: notes.merged(base: base.notes, theirs: theirs.notes))
        }
    }

    private var reviews: [Key: Review] = [:]
    public var selectedRate: Float = 1
    public var feedback = ""

    public init() {}

    public init(draft: DraftDocument) throws {
        self = try draft.review(Self.self) ?? Self()
    }

    private func key(_ item: StudyItem) -> Key {
        Key(id: item.id, digest: item.attachmentDigest)
    }

    public func changed(_ item: StudyItem) -> Bool {
        reviews.keys.contains { $0.id == item.id && $0.digest != item.attachmentDigest }
    }

    public func verdict(for item: StudyItem) -> Verdict {
        reviews[key(item)]?.verdict ?? .unrated
    }

    public mutating func evaluate(_ item: StudyItem, as verdict: Verdict, spec: RateSpec) {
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
        reviews[key(item), default: Review()].verdict = verdict
    }

    public mutating func rate(_ item: StudyItem, value: ScaleValue, spec: RateSpec) {
        evaluate(item, as: .rated(Score(valueId: value.id)), spec: spec)
    }

    public func restore(_ item: StudyItem) -> MediaPlaybackState {
        MediaPlaybackState(playheadMs: reviews[key(item)]?.playheadMs ?? 0, rate: selectedRate)
    }

    public mutating func remember(_ state: MediaPlaybackState, for item: StudyItem) {
        selectedRate = state.selectedRate
        reviews[key(item), default: Review()].playheadMs = state.playheadMs
    }

    public func capturePlayheadAnchor(
        for item: StudyItem,
        playheadMs: Int64? = nil,
        point: NormalizedPoint? = nil
    ) -> PlayheadAnchor {
        PlayheadAnchor(itemId: item.id, attachmentDigest: item.attachmentDigest,
                       playheadMs: playheadMs.map(MediaCount.init(milliseconds:)), point: point)
    }

    public mutating func addNote(_ text: String, at anchor: PlayheadAnchor) {
        guard text.hasText else { return }
        let note = MediaItemNote(itemId: anchor.itemId, attachmentDigest: anchor.attachmentDigest,
                                 playheadMs: anchor.playheadMs, point: anchor.point, text: text)
        let key = Key(id: note.itemId, digest: note.attachmentDigest)
        reviews[key, default: Review()].notes.append(note)
    }

    public func notes(for items: [StudyItem]) -> [MediaItemNote] {
        var seen = Set<Key>()
        return items.flatMap { seen.insert(key($0)).inserted ? reviews[key($0)]?.notes ?? [] : [] }
    }

    public func answer(for spec: RateSpec, earlyStop feedback: String? = nil) -> RateAnswer? {
        let ratings = spec.items.compactMap { item in
            verdict(for: item).evaluation().map { Rating(itemId: item.id, evaluation: $0) }
        }
        let result: RatingResult = if let feedback {
            .earlyStop(PartialRatings(feedback: feedback, observations: ratings))
        } else {
            .complete(Ratings(ratings: ratings))
        }
        guard spec.accepts(result) else { return nil }
        return RateAnswer(result: result, itemNotes: notes(for: spec.items))
    }
}

extension MediaReviewEngine: ReviewProgress {
    public func merged(base: Self, theirs: Self) -> Self {
        var result = self
        result.reviews = reviews.merged(base: base.reviews, theirs: theirs.reviews) {
            $0.merged(base: $1 ?? Review(), theirs: $2)
        }
        result.selectedRate = merge(selectedRate, base: base.selectedRate,
                                    theirs: theirs.selectedRate)
        result.feedback = merge(feedback, base: base.feedback, theirs: theirs.feedback)
        return result
    }
}
