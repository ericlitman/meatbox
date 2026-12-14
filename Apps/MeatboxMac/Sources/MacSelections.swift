import Foundation
import MeatboxCore

struct MacSelections: Codable {
    enum RatingChoice: Codable, Hashable {
        case score(String), negative, broken
    }

    var custom = ""
    var wrapUp = false
    var subset: Set<String> = []
    var orders: [String: [String]] = [:]
    var noPreference: Set<String> = []
    var ratings: [String: RatingChoice] = [:]
    var reasons: [String: String] = [:]
    var stopEarly = false
    var feedback = ""
    var observedBuild = ""
    var checks: [String: CheckStatus] = [:]
    var notes: [String: String] = [:]
    var disposition: Disposition?

    func answer(for request: DecisionRequest, draft: DraftDocument) throws -> AnswerPayload {
        switch request.interaction {
        case let .choice(spec):
            let selected = draft.selectedChoiceId
            let response = selected == nil && spec.allowCustomResponse ? custom : nil
            return .choose(selected, custom: response, scopes: draft.scopeExtensions)
        case .response: return .respond(draft.generalNote ?? "", wrapUp: wrapUp)
        case let .subset(spec):
            let ids = spec.items.map(\.id).filter(subset.contains)
            guard !ids.isEmpty else { throw InboxError.invalidAction("Select items to recheck.") }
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
            let preference: JSONValue
            if noPreference.contains(set.id) {
                preference = .object(["kind": .string("noPreference")])
            } else if let order = orders[set.id], order.count == set.variants.count {
                preference = .object(["kind": .string("ordered"),
                                      "variantIds": .array(order.map(JSONValue.string))])
            } else {
                return nil
            }
            return .object(["setId": .string(set.id), "preference": preference])
        }
        return try study(.rank, field: "rankings", values: values, total: spec.sets.count)
    }

    private func rating(_ spec: RateSpec) throws -> AnswerPayload {
        let values = spec.items.compactMap { item -> JSONValue? in
            guard let choice = ratings[item.id] else { return nil }
            let evaluation: JSONValue = switch choice {
            case let .score(value): .object(["kind": .string("rated"), "valueId": .string(value)])
            case .negative: .object(["kind": .string("skippedNegative")])
            case .broken: .object(["kind": .string("broken"),
                                   "reason": .string(reasons[item.id] ?? "")])
            }
            return .object(["itemId": .string(item.id), "evaluation": evaluation])
        }
        return try study(.rate, field: "ratings", values: values, total: spec.items.count)
    }

    private func study(
        _ kind: InteractionKind,
        field: String,
        values: [JSONValue],
        total: Int
    ) throws -> AnswerPayload {
        guard stopEarly || values.count == total else {
            throw InboxError.invalidAction("Finish the remaining items.")
        }
        let result: JSONValue = stopEarly
            ? .object(["kind": .string("earlyStop"), "feedback": .string(feedback),
                       "observations": .array(values)])
            : .object(["kind": .string("complete"), field: .array(values)])
        return try JSONValue.object(["kind": .string(kind.rawValue), "result": result]).decoded()
    }

    private func build(_ spec: BuildCheckSpec) throws -> AnswerPayload {
        guard let disposition, !observedBuild.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw InboxError.invalidAction("Enter the observed build and choose a result.")
        }
        let results = spec.checks.map { check -> JSONValue in
            let status = checks[check.id] ?? .untouched
            return .object(["id": .string(check.id), "result": .string(status.rawValue),
                            "attachmentIds": .array([]),
                            "note": notes[check.id].map(JSONValue.string) ?? .null])
        }
        return try JSONValue.object([
            "kind": .string("buildCheck"), "observedBuild": .string(observedBuild),
            "checks": .array(results), "disposition": .string(disposition.rawValue),
        ]).decoded()
    }
}
