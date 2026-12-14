import Foundation
import MeatboxCore

struct ExactStringKey: Hashable, Codable, Sendable {
    let rawValue: String

    init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue.utf8.elementsEqual(rhs.rawValue.utf8)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(Array(rawValue.utf8))
    }

    static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        lhs.rawValue.utf8.lexicographicallyPrecedes(rhs.rawValue.utf8)
    }
}

struct MacSelections: Codable, Equatable {
    enum RatingChoice: Codable, Hashable {
        case score(ExactStringKey), negative, broken

        var label: String {
            switch self {
            case let .score(value): value.rawValue
            case .negative: "Skipped as negative"
            case .broken: "Broken"
            }
        }
    }

    var custom = ""
    var wrapUp = false
    var subset: Set<ExactStringKey> = []
    var orders: [ExactStringKey: [ExactStringKey]] = [:]
    var noPreference: Set<ExactStringKey> = []
    var broken: Set<ExactStringKey> = []
    var ratings: [ExactStringKey: RatingChoice] = [:]
    var reasons: [ExactStringKey: String] = [:]
    var stopEarly = false
    var feedback = ""
    var observedBuild = ""
    var checks: [ExactStringKey: CheckStatus] = [:]
    var notes: [ExactStringKey: String] = [:]
    var disposition: Disposition?

    init() {}

    init(correcting answer: AnswerPayload, document: inout DraftDocument) throws {
        switch answer {
        case let .choice(value):
            document.selectedChoiceId = value.selectedChoiceId
            document.scopeExtensions = value.scopes
            custom = value.customResponse ?? ""
        case let .response(value):
            document.generalNote = value.text
            wrapUp = value.wrapUp
        case let .subset(value):
            subset = Set(value.selectedItemIds.map { ExactStringKey($0) })
        case let .rank(value):
            seed(value.result)
        case let .rate(value):
            seed(value.result)
        case let .buildCheck(value):
            observedBuild = value.observedBuild
            disposition = value.disposition
            for check in value.checks {
                checks[ExactStringKey(check.id)] = check.result
                notes[ExactStringKey(check.id)] = check.note
            }
        case .permission, .unknown:
            throw InboxError.invalidAction("This answer cannot be corrected here.")
        }
    }

    private mutating func seed(_ result: RankingResult) {
        switch result {
        case let .complete(result):
            seed(result.rankings)
        case let .earlyStop(result):
            stopEarly = true
            feedback = result.feedback
            seed(result.observations)
        }
    }

    private mutating func seed(_ result: RatingResult) {
        switch result {
        case let .complete(result):
            seed(result.ratings)
        case let .earlyStop(result):
            stopEarly = true
            feedback = result.feedback
            seed(result.observations)
        }
    }

    private mutating func seed(_ rankings: [Ranking]) {
        for ranking in rankings {
            let key = ExactStringKey(ranking.setId)
            switch ranking.preference {
            case let .ordered(order):
                orders[key] = order.variantIds.map { ExactStringKey($0) }
            case .noPreference:
                noPreference.insert(key)
            case let .broken(item):
                broken.insert(key)
                reasons[key] = item.reason
            }
        }
    }

    private mutating func seed(_ ratings: [Rating]) {
        for rating in ratings {
            let key = ExactStringKey(rating.itemId)
            switch rating.evaluation {
            case let .rated(score):
                self.ratings[key] = .score(ExactStringKey(score.valueId))
            case .skippedNegative:
                self.ratings[key] = .negative
            case let .broken(item):
                self.ratings[key] = .broken
                reasons[key] = item.reason
            }
        }
    }

    mutating func rank(_ variant: String, in set: String) {
        let key = ExactStringKey(set)
        noPreference.remove(key)
        broken.remove(key)
        orders[key, default: []].append(ExactStringKey(variant))
    }

    mutating func undoRank(in set: String) {
        _ = orders[ExactStringKey(set)]?.popLast()
    }

    mutating func preferNone(_ active: Bool, in set: String) {
        let key = ExactStringKey(set)
        guard active else {
            noPreference.remove(key)
            return
        }
        noPreference.insert(key)
        broken.remove(key)
        orders[key] = nil
    }

    mutating func markBroken(_ active: Bool, in set: String) {
        let key = ExactStringKey(set)
        guard active else {
            broken.remove(key)
            return
        }
        broken.insert(key)
        noPreference.remove(key)
        orders[key] = nil
    }

    func answer(
        for request: DecisionRequest,
        draft: DraftDocument,
        correcting saved: AnswerPayload? = nil
    ) throws -> AnswerPayload {
        let answer = try ordinaryAnswer(for: request, draft: draft)
        guard let saved else { return answer }
        return try answer.keepingAnnotations(of: saved)
    }

    private func ordinaryAnswer(
        for request: DecisionRequest,
        draft: DraftDocument
    ) throws -> AnswerPayload {
        switch request.interaction {
        case let .choice(spec):
            let selected = draft.selectedChoiceId
            let response = selected == nil && spec.allowCustomResponse ? custom : nil
            return .choose(selected, custom: response, scopes: draft.scopeExtensions)
        case .response: return .respond(draft.generalNote ?? "", wrapUp: wrapUp)
        case let .subset(spec):
            let ids = spec.items.map(\.id).filter { subset.contains(ExactStringKey($0)) }
            return try JSONValue.object([
                "kind": .string("subset"), "permittedAction": .string("recheck"),
                "selectedItemIds": .array(ids.map(JSONValue.string)),
            ]).decoded()
        case let .rank(spec): return try ranking(spec)
        case let .rate(spec): return try rating(spec)
        case let .buildCheck(spec): return try build(spec)
        default: throw InboxError.invalidAction("No ordinary answer")
        }
    }

    private func ranking(_ spec: RankSpec) throws -> AnswerPayload {
        let values = spec.sets.compactMap { set -> JSONValue? in
            let key = ExactStringKey(set.id)
            let preference: JSONValue
            if broken.contains(key) {
                preference = .object(["kind": .string("broken"),
                                      "reason": .string(reasons[key] ?? "")])
            } else if noPreference.contains(key) {
                preference = .object(["kind": .string("noPreference")])
            } else if let order = orders[key], order.count == set.variants.count {
                preference = .object(["kind": .string("ordered"),
                                      "variantIds": .array(order.map { .string($0.rawValue) })])
            } else {
                return nil
            }
            return .object(["setId": .string(set.id), "preference": preference])
        }
        return try study(.rank, field: "rankings", values: values,
                         complete: values.count == spec.sets.count)
    }

    private func rating(_ spec: RateSpec) throws -> AnswerPayload {
        let values = spec.items.compactMap { item -> JSONValue? in
            let key = ExactStringKey(item.id)
            guard let choice = ratings[key] else { return nil }
            let evaluation: JSONValue = switch choice {
            case let .score(value):
                .object(["kind": .string("rated"), "valueId": .string(value.rawValue)])
            case .negative: .object(["kind": .string("skippedNegative")])
            case .broken: .object(["kind": .string("broken"),
                                   "reason": .string(reasons[key] ?? "")])
            }
            return .object(["itemId": .string(item.id), "evaluation": evaluation])
        }
        let partialAllowed = spec.completion == .allowEarlyStop
        return try study(.rate, field: "ratings", values: values,
                         complete: partialAllowed || values.count == spec.items.count)
    }

    private func study(
        _ kind: InteractionKind,
        field: String,
        values: [JSONValue],
        complete: Bool
    ) throws -> AnswerPayload {
        guard stopEarly || complete else {
            throw InboxError.invalidAction("Finish the remaining items.")
        }
        let result: JSONValue = stopEarly
            ? .object(["kind": .string("earlyStop"), "feedback": .string(feedback),
                       "observations": .array(values)])
            : .object(["kind": .string("complete"), field: .array(values)])
        return try JSONValue.object(["kind": .string(kind.rawValue), "result": result]).decoded()
    }

    var summary: [String] {
        func pairs<Value>(
            _ values: [ExactStringKey: Value],
            _ text: (Value) -> String
        ) -> [String] {
            values.sorted { ExactStringKey.precedes($0.key, $1.key) }
                .map { "\($0.key.rawValue): \(text($0.value))" }
        }
        func labeled(_ label: String, _ keys: Set<ExactStringKey>) -> [String] {
            keys.sorted(by: ExactStringKey.precedes).map { "\(label): \($0.rawValue)" }
        }
        let chosen = subset.sorted(by: ExactStringKey.precedes).map(\.rawValue)
        let text = [custom, chosen.joined(separator: ", "), feedback, observedBuild]
        let flags = [wrapUp ? "Wrap up" : "", stopEarly ? "Stopped early" : ""]
        let studies = pairs(orders) { $0.map(\.rawValue).joined(separator: ", ") }
            + labeled("No preference", noPreference) + labeled("Broken", broken)
            + pairs(ratings) { $0.label } + pairs(reasons) { $0 }
        let checked = pairs(checks) { $0.rawValue } + pairs(notes) { $0 }
        let result = [disposition?.rawValue ?? ""]
        return (text + flags + studies + checked + result).filter { !$0.isEmpty }
    }

    private func build(_ spec: BuildCheckSpec) throws -> AnswerPayload {
        guard let disposition, !observedBuild.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw InboxError.invalidAction("Enter the observed build and choose a result.")
        }
        let results = spec.checks.map { check -> JSONValue in
            let key = ExactStringKey(check.id)
            let status = checks[key] ?? .untouched
            return .object(["id": .string(check.id), "result": .string(status.rawValue),
                            "attachmentIds": .array([]),
                            "note": notes[key].map(JSONValue.string) ?? .null])
        }
        return try JSONValue.object([
            "kind": .string("buildCheck"), "observedBuild": .string(observedBuild),
            "checks": .array(results), "disposition": .string(disposition.rawValue),
        ]).decoded()
    }
}

extension AnswerPayload {
    private static let annotations = ["pins", "candidateNotes", "flaggedPairIds", "itemNotes"]

    func keepingAnnotations(of saved: AnswerPayload) throws -> AnswerPayload {
        guard case var .object(fields) = try JSONValue(encoding: self),
              case let .object(previous) = try JSONValue(encoding: saved),
              fields["kind"] == previous["kind"] else { return self }
        for key in Self.annotations where fields[key] == nil {
            fields[key] = previous[key]
        }
        return try JSONValue.object(fields).decoded()
    }
}

extension DraftDocument {
    func includes(_ scope: String) -> Bool {
        scopeExtensions.contains { ExactStringKey($0) == ExactStringKey(scope) }
    }

    mutating func include(_ scope: String, _ included: Bool) {
        let key = ExactStringKey(scope)
        scopeExtensions.removeAll { ExactStringKey($0) == key }
        if included {
            scopeExtensions.append(scope)
        }
    }

    mutating func apply(_ edited: Self, since base: Self) {
        let choice = edited.selectedChoiceId.map { ExactStringKey($0) }
        if choice != base.selectedChoiceId.map({ ExactStringKey($0) }) {
            selectedChoiceId = edited.selectedChoiceId
        }
        adopt(\.items, from: edited, since: base)
        adopt(\.generalNote, from: edited, since: base)
        adopt(\.askBackDraft, from: edited, since: base)
        let before = Set(base.scopeExtensions.map { ExactStringKey($0) })
        let after = Set(edited.scopeExtensions.map { ExactStringKey($0) })
        let removed = before.subtracting(after)
        scopeExtensions.removeAll { removed.contains(ExactStringKey($0)) }
        let present = Set(scopeExtensions.map { ExactStringKey($0) })
        scopeExtensions += edited.scopeExtensions.filter {
            !before.contains(ExactStringKey($0)) && !present.contains(ExactStringKey($0))
        }
    }

    private mutating func adopt(
        _ field: WritableKeyPath<Self, some Equatable>,
        from edited: Self,
        since base: Self
    ) {
        if edited[keyPath: field] != base[keyPath: field] {
            self[keyPath: field] = edited[keyPath: field]
        }
    }
}
