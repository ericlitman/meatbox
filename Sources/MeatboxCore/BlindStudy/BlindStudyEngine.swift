import CryptoKit
import Foundation

public struct BlindStudyEngine: Equatable, Sendable {
    public struct Progress: Codable, Equatable, Sendable {
        var sets: [String: Picks] = [:]
        public private(set) var history: [Picks] = []
        public var media = MediaReviewEngine()
        public var feedback = ""
        var current: String?

        mutating func archive(_ picks: Picks) {
            history.append(picks)
        }
    }

    public struct Picks: Codable, Equatable, Sendable {
        public let set: RankSet
        public fileprivate(set) var selected: [String] = []
        public fileprivate(set) var exception: Preference?

        func matches(_ group: RankSet) -> Bool {
            group.variants.count == set.variants.count && group.variants.allSatisfy { item in
                set.variants.contains {
                    $0.id.utf8.elementsEqual(item.id.utf8)
                        && $0.attachmentDigest == item.attachmentDigest
                }
            }
        }
    }

    public let spec: RankSpec
    public let evidence: Evidence
    public private(set) var index: Int
    public private(set) var viewedVariantId: String?
    public var progress: Progress

    public init(spec: RankSpec, evidence: Evidence, draft: DraftDocument? = nil) throws {
        guard !spec.sets.isEmpty, spec.sets.allSatisfy({ $0.variants.count >= 2 })
        else { throw ContractError.invalid("rank sets") }
        self.spec = spec
        self.evidence = evidence
        var saved = try draft?.review(Progress.self) ?? Progress()
        index = spec.sets.firstIndex { $0.id == saved.current } ?? 0
        for (key, value) in saved.sets {
            guard !spec.sets.contains(where: { $0.id == key && value.matches($0) }) else {
                if let exception = value.exception, !spec.permits(exception) {
                    saved.sets[key]?.exception = nil
                }
                continue
            }
            saved.archive(value)
            saved.sets[key] = nil
        }
        progress = saved
    }

    public var current: RankSet {
        spec.sets[index]
    }

    public var picks: Picks {
        progress.sets[current.id] ?? Picks(set: current)
    }

    public var preference: Preference? {
        preference(for: current)
    }

    public var nextPlace: Int? {
        guard preference == nil, available(current) else { return nil }
        switch picks.selected.count {
        case 0: return 1
        case 1: return current.variants.count
        default: return picks.selected.count
        }
    }

    private func available(_ set: RankSet) -> Bool {
        set.variants.allSatisfy { $0.attachment(in: evidence, blind: spec.blind) != nil }
    }

    private func preference(for set: RankSet) -> Preference? {
        guard let picks = progress.sets[set.id] else { return nil }
        if let exception = picks.exception {
            return spec.permits(exception) ? exception : nil
        }
        let ids = set.variants.map(\.id)
        var order = picks.selected
        guard order.count == ids.count - 1, order.validSubset(of: ids), available(set),
              let remaining = ids.first(where: { !order.contains($0) }) else { return nil }
        order.append(remaining)
        if ids.count > 2 {
            order.append(order.remove(at: 1))
        }
        return .ordered(Ordering(variantIds: order))
    }

    public mutating func view(_ id: String) {
        if current.variants.contains(where: { $0.id == id }) {
            viewedVariantId = id
        }
    }

    public mutating func go(to position: Int) {
        guard spec.sets.indices.contains(position) else { return }
        index = position
        progress.current = current.id
        viewedVariantId = nil
    }

    public mutating func nextUnrated() {
        for offset in 1 ... spec.sets.count {
            let position = (index + offset) % spec.sets.count
            if preference(for: spec.sets[position]) == nil {
                go(to: position)
                return
            }
        }
    }

    public mutating func pick(_ id: String) {
        guard nextPlace != nil, !picks.selected.contains(id),
              current.variants.contains(where: { $0.id == id }) else { return }
        var updated = picks
        updated.selected.append(id)
        updated.exception = nil
        progress.sets[current.id] = updated
    }

    public mutating func noPreference() {
        guard spec.allowNoPreference, preference == nil else { return }
        var updated = picks
        updated.exception = .noPreference
        progress.sets[current.id] = updated
    }

    public mutating func broken(reason: String) {
        guard spec.permittedExceptions.contains("broken"), reason.hasText,
              preference == nil else { return }
        var updated = picks
        updated.exception = .broken(BrokenItem(reason: reason))
        progress.sets[current.id] = updated
    }

    public mutating func undoLastPick() {
        var updated = picks
        if updated.exception != nil {
            updated.exception = nil
        } else {
            _ = updated.selected.popLast()
        }
        progress.sets[current.id] = updated
    }

    public func answer(earlyStop feedback: String? = nil) -> RankAnswer? {
        let rankings = spec.sets.compactMap { set in
            preference(for: set).map { Ranking(setId: set.id, preference: $0) }
        }
        let result: RankingResult = if let feedback {
            .earlyStop(PartialRankings(feedback: feedback, observations: rankings))
        } else {
            .complete(Rankings(rankings: rankings))
        }
        guard spec.accepts(result) else { return nil }
        return RankAnswer(
            result: result,
            itemNotes: progress.media.notes(for: spec.sets.flatMap(\.variants))
        )
    }
}

public protocol ReviewProgress: Codable, Equatable, Sendable {
    func merged(base: Self, theirs: Self) -> Self
}

func merge<Value: Equatable>(_ mine: Value, base: Value, theirs: Value) -> Value {
    mine == base ? theirs : mine
}

extension Dictionary where Value: Equatable {
    func merged(
        base: Self,
        theirs: Self,
        conflict: (Value, Value?, Value) -> Value
    ) -> Self {
        var result: Self = [:]
        for key in Set(keys).union(theirs.keys) {
            let (mine, original, other) = (self[key], base[key], theirs[key])
            if mine == original {
                result[key] = other
            } else if other == original {
                result[key] = mine
            } else if let mine, let other {
                result[key] = conflict(mine, original, other)
            } else {
                result[key] = mine
            }
        }
        return result
    }
}

extension Array where Element: Equatable {
    func merged(base: Self, theirs: Self) -> Self {
        self + theirs.filter { !base.contains($0) && !contains($0) }
    }
}

extension BlindStudyEngine.Progress: ReviewProgress {
    public func merged(base: Self, theirs: Self) -> Self {
        var result = self
        result.sets = sets.merged(base: base.sets, theirs: theirs.sets) { mine, _, _ in mine }
        result.history = history.merged(base: base.history, theirs: theirs.history)
        result.media = media.merged(base: base.media, theirs: theirs.media)
        result.feedback = merge(feedback, base: base.feedback, theirs: theirs.feedback)
        result.current = merge(current, base: base.current, theirs: theirs.current)
        return result
    }
}

public struct ReviewDraft: Sendable {
    public let document: DraftDocument
    public let store: DraftFileStore
    public let sync: DraftSyncCoordinator

    public init(document: DraftDocument, store: DraftFileStore, sync: DraftSyncCoordinator) {
        self.document = document
        self.store = store
        self.sync = sync
    }

    public func save<Value: ReviewProgress>(_ progress: Value, from base: Value) throws -> Value {
        var merged = progress
        try store.revise(document) { draft in
            let theirs = try draft.review(Value.self)
            merged = progress.merged(base: base, theirs: theirs ?? base)
            guard merged != theirs else { return false }
            try draft.setReview(merged)
            draft.updatedAt = try Timestamp(Date().ISO8601Format())
            return true
        }
        return merged
    }

    public func latest<Value: Decodable>(_: Value.Type) throws -> Value? {
        try store.load(document.requestId, revision: document.baseRevision)?.draft
            .review(Value.self)
    }

    public func synchronize() async throws {
        try await sync.sync(document.requestId, revision: document.baseRevision)
    }
}

private let reviewVersion = 1

private struct ReviewEnvelope<Progress> {
    let meatboxReview: Int
    let progress: Progress
}

extension ReviewEnvelope: Decodable where Progress: Decodable {}
extension ReviewEnvelope: Encodable where Progress: Encodable {}

private extension ItemDraft {
    static let reviewId = "meatbox.review"

    func isReview(marker: ContentDigest) -> Bool {
        guard itemId == Self.reviewId, attachmentDigest == marker, let ratingDraft,
              let envelope = try? JSONDecoder().decode(ReviewEnvelope<JSONValue>.self,
                                                       from: Data(ratingDraft.utf8))
        else { return false }
        return envelope.meatboxReview == reviewVersion
    }
}

extension DraftDocument {
    private func reviewMarker() throws -> ContentDigest {
        let seed = "meatbox.review.v1:\(requestId.stringValue):\(baseRevision)"
        return try ContentDigest("sha256:" + SHA256.hash(data: Data(seed.utf8)).hex)
    }

    func review<T: Decodable>(_: T.Type) throws -> T? {
        let marker = try reviewMarker()
        guard let data = items.first(where: { $0.isReview(marker: marker) })?.ratingDraft
        else { return nil }
        return try JSONDecoder().decode(ReviewEnvelope<T>.self, from: Data(data.utf8)).progress
    }

    mutating func setReview(_ progress: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let envelope = ReviewEnvelope(meatboxReview: reviewVersion, progress: progress)
        let marker = try reviewMarker()
        let text = try String(bytes: encoder.encode(envelope), encoding: .utf8)
        items.removeAll { $0.isReview(marker: marker) }
        items.append(ItemDraft(itemId: ItemDraft.reviewId, attachmentDigest: marker, note: nil,
                               pins: [], viewport: nil, playheadMs: nil, ratingDraft: text))
    }
}
