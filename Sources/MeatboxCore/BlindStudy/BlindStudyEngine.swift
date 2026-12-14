import Foundation

public struct BlindStudyEngine: Equatable, Sendable {
    struct SetEntry: Codable, Equatable {
        var picks: [String] = []
        var exception: Preference?
    }

    public let spec: RankSpec
    public let evidence: Evidence
    public private(set) var document: DraftDocument
    public private(set) var index = 0

    public init(spec: RankSpec, evidence: Evidence, document: DraftDocument) throws {
        guard !spec.sets.isEmpty, spec.sets.allSatisfy({ $0.variants.count >= 2 })
        else { throw ContractError.invalid("rank sets") }
        self.spec = spec
        self.evidence = evidence
        self.document = document
        index = spec.sets.firstIndex { preference(for: $0) == nil } ?? 0
    }

    public var current: RankSet {
        spec.sets[index]
    }

    public var picks: [String] {
        entry(current)?.picks ?? []
    }

    public var preference: Preference? {
        preference(for: current)
    }

    public var nextPlace: Int? {
        guard preference == nil, available(current) else { return nil }
        switch picks.count {
        case 0: return 1
        case 1: return current.variants.count
        default: return picks.count
        }
    }

    public var feedback: String {
        document.generalNote ?? ""
    }

    private func entry(_ set: RankSet) -> SetEntry? {
        document.payload(SetEntry.self, item: set.id, digest: set.draftDigest)
    }

    private mutating func write(_ change: (inout SetEntry) -> Void) {
        let set = current
        var updated = entry(set) ?? SetEntry()
        change(&updated)
        document.edit(set.id, digest: set.draftDigest) { $0.encode(updated) }
    }

    private func available(_ set: RankSet) -> Bool {
        set.variants.allSatisfy { $0.attachment(in: evidence, blind: spec.blind) != nil }
    }

    private func preference(for set: RankSet) -> Preference? {
        guard let entry = entry(set) else { return nil }
        if let exception = entry.exception {
            return spec.permits(exception) ? exception : nil
        }
        guard available(set), let order = set.ordered(entry.picks) else { return nil }
        return .ordered(Ordering(variantIds: order))
    }

    public mutating func go(to position: Int) {
        if spec.sets.indices.contains(position) {
            index = position
        }
    }

    public func nextUnrated() -> Int {
        (1 ... spec.sets.count).lazy.map { (index + $0) % spec.sets.count }
            .first { preference(for: spec.sets[$0]) == nil } ?? index
    }

    public mutating func pick(_ id: String, as place: Int) {
        guard nextPlace == place, !picks.contains(id),
              current.variants.contains(where: { $0.id == id }) else { return }
        write {
            $0.picks.append(id)
            $0.exception = nil
        }
    }

    public mutating func noPreference() {
        guard spec.allowNoPreference, preference == nil else { return }
        write { $0.exception = .noPreference }
    }

    public mutating func broken(reason: String) {
        guard spec.permittedExceptions.contains("broken"), reason.hasText,
              preference == nil else { return }
        write { $0.exception = .broken(BrokenItem(reason: reason)) }
    }

    public mutating func undoLastPick(showing shown: [String], _ shownPreference: Preference?) {
        guard picks == shown, preference == shownPreference else { return }
        write { entry in
            if entry.exception != nil {
                entry.exception = nil
            } else {
                _ = entry.picks.popLast()
            }
        }
    }

    public mutating func setFeedback(_ text: String) {
        document.generalNote = text.isEmpty ? nil : text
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
        return RankAnswer(result: result,
                          itemNotes: document.notes(for: spec.sets.flatMap(\.variants)))
    }
}

extension RankSet {
    func ordered(_ picks: [String]) -> [String]? {
        let ids = variants.map(\.id)
        var order = picks
        guard order.count == ids.count - 1, order.validSubset(of: ids),
              let remaining = ids.first(where: { !order.contains($0) }) else { return nil }
        order.append(remaining)
        if ids.count > 2 {
            order.append(order.remove(at: 1))
        }
        return order
    }

    var draftDigest: ContentDigest {
        let lines = variants.map { $0.id + "\t" + $0.attachmentDigest.stringValue + "\n" }
        return ContentDigest(hashing: "meatbox.rankset.v1\n" + id + "\n" + lines.joined())
    }
}
