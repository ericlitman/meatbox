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

public struct ReviewDraft: Sendable {
    public let document: DraftDocument
    public let store: DraftFileStore
    public let sync: DraftSyncCoordinator

    public init(document: DraftDocument, store: DraftFileStore, sync: DraftSyncCoordinator) {
        self.document = document
        self.store = store
        self.sync = sync
    }

    public func save<Value: Codable>(_ progress: Value, from base: Value) throws -> Value {
        var merged = progress
        try store.revise(document) { draft in
            let theirs = try draft.review(JSONValue.self)
            let mine = try JSONValue(encoding: progress)
            guard let value = try mine.merging(base: JSONValue(encoding: base), theirs: theirs)
            else { return false }
            merged = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(value))
            guard value != theirs else { return false }
            try draft.setReview(value)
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

private extension ItemDraft {
    static let reviewId = "meatbox.review"

    var isReview: Bool {
        guard itemId == Self.reviewId, let ratingDraft else { return false }
        return "sha256:" + SHA256.hash(data: Data(ratingDraft.utf8)).hex
            == attachmentDigest.stringValue
    }
}

extension DraftDocument {
    func review<T: Decodable>(_ type: T.Type) throws -> T? {
        guard let data = items.first(where: \.isReview)?.ratingDraft else { return nil }
        return try JSONDecoder().decode(type, from: Data(data.utf8))
    }

    mutating func setReview(_ progress: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let bytes = try encoder.encode(progress)
        let digest = try ContentDigest("sha256:" + SHA256.hash(data: bytes).hex)
        items.removeAll(where: \.isReview)
        items.append(ItemDraft(itemId: ItemDraft.reviewId, attachmentDigest: digest, note: nil,
                               pins: [], viewport: nil, playheadMs: nil,
                               ratingDraft: String(data: bytes, encoding: .utf8)))
    }
}

extension JSONValue {
    func merging(base: JSONValue?, theirs: JSONValue?) -> JSONValue? {
        if self == base {
            return theirs
        }
        guard theirs != base, case let .object(mine) = self, case let .object(other)? = theirs
        else { return self }
        var original: [String: JSONValue] = [:]
        if case let .object(fields)? = base {
            original = fields
        }
        var result: [String: JSONValue] = [:]
        for key in Set(mine.keys).union(other.keys) {
            if let value = mine[key] {
                result[key] = value.merging(base: original[key], theirs: other[key])
            } else if original[key] == nil {
                result[key] = other[key]
            }
        }
        return .object(result)
    }
}
