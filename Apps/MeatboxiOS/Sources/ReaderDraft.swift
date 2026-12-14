import MeatboxCore
import SwiftUI

@MainActor @Observable
final class ReaderDraft {
    let store: InboxStore
    let request: DecisionRequest
    private let surface = UUID()
    private var viewport = DraftViewport()
    private(set) var document: DraftDocument
    private(set) var branches: [DraftBranch] = []
    private(set) var previous: DraftDocument?
    var issue: String?

    init(store: InboxStore, request: DecisionRequest) {
        self.store = store
        self.request = request
        document = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    }

    func load() {
        store.editHere(document.requestId, surface: surface)
        do {
            let drafts = store.engine.drafts
            let revision = document.baseRevision
            if let saved = try drafts.load(document.requestId, revision: revision) {
                document = saved.draft
                viewport = saved.viewport
                branches = saved.conflictBranches
            }
            if revision > 1 {
                previous = try drafts.load(document.requestId, revision: revision - 1)?.draft
            }
        } catch { issue = "Couldn’t read the saved draft." }
    }

    func close() {
        store.release(document.requestId, surface: surface)
        let draft = document
        Task {
            try? await store.engine.draftSync?.sync(draft.requestId, revision: draft.baseRevision)
            try? await store.reload()
        }
    }

    func edit(_ change: (inout DraftDocument) throws -> Void) {
        do {
            var next = document
            try change(&next)
            let timestamp = Date().ISO8601Format(.init(includingFractionalSeconds: true))
            next.updatedAt = try Timestamp(timestamp)
            try store.edit(next, viewport: viewport, surface: surface)
            document = next
            issue = nil
        } catch { issue = "Couldn’t save this edit." }
    }

    func text(_ field: WritableKeyPath<DraftDocument, String?>) -> Binding<String> {
        Binding(get: { self.document[keyPath: field] ?? "" }, set: { value in
            self.edit { $0[keyPath: field] = value }
        })
    }

    func value(_ key: String, digest: ContentDigest? = nil) -> Binding<String> {
        let hash = digest ?? request.revision.contentDigest
        return Binding(get: {
            self.document.item(key, digest: hash)?.note ?? ""
        }, set: { value in
            self.edit { draft in
                let old = draft.item(key, digest: hash)
                draft.items.removeAll { $0 == old }
                var fields: [String: JSONValue] = [
                    "itemId": .string(key), "attachmentDigest": .string(hash.stringValue),
                    "pins": .array([]),
                ]
                if let old, case let .object(saved) = try JSONValue(encoding: old) {
                    fields = saved
                }
                fields["note"] = .string(value)
                try draft.items.append(decodeFields(fields))
            }
        })
    }

    func flag(_ key: String) -> Binding<Bool> {
        let field = value(key)
        return Binding(get: { field.wrappedValue == "yes" },
                       set: { field.wrappedValue = $0 ? "yes" : "" })
    }

    func selected(_ option: String) -> Binding<Bool> {
        Binding(get: { self.document.scopeExtensions.contains(option) }, set: { selected in
            self.edit {
                $0.scopeExtensions.removeAll { $0 == option }
                if selected {
                    $0.scopeExtensions.append(option)
                }
            }
        })
    }

    var response: String {
        value("response").wrappedValue
    }

    var feedback: String {
        value("feedback").wrappedValue
    }

    private var choiceAnswer: AnswerPayload? {
        if let choice = document.selectedChoiceId {
            return .choose(
                choice,
                scopes: document.scopeExtensions
            )
        }
        guard !response.isBlank else { return nil }
        return .choose(nil, custom: response, scopes: document.scopeExtensions)
    }

    func answer() throws -> AnswerPayload? {
        switch request.interaction {
        case .choice: return choiceAnswer
        case .response:
            guard !response.isBlank else { return nil }
            return .respond(response, wrapUp: flag("wrapUp").wrappedValue)
        case .subset:
            guard !document.scopeExtensions.isEmpty else { return nil }
            return try .subset(decodeFields([
                "selectedItemIds": JSONValue(encoding: document.scopeExtensions),
                "permittedAction": .string("recheck"),
            ]))
        case let .rank(spec): return try ranking(spec)
        case let .rate(spec): return try ratings(spec)
        case let .buildCheck(spec): return try checks(spec)
        case .artifact, .permission, .unknown: return nil
        }
    }

    func picks(_ set: RankSet) -> [String] {
        let text = value("rank:\(set.id)").wrappedValue
        return (try? JSONDecoder().decode([String].self, from: Data(text.utf8))) ?? []
    }

    func pick(_ item: StudyItem?, in set: RankSet) {
        var ids = picks(set)
        if let item {
            ids.append(item.id)
        } else if !ids.isEmpty {
            ids.removeLast()
        }
        do {
            let order = try JSONValue(encoding: ids).canonicalJSON()
            value("rank:\(set.id)").wrappedValue = order
        } catch { issue = "Couldn’t save the ranking." }
    }

    func order(_ set: RankSet) -> [String] {
        let ids = picks(set)
        guard ids.count == set.variants.count - 1 else { return ids }
        let remaining = set.variants.map(\.id).filter { !ids.contains($0) }
        if set.variants.count == 3 {
            return Array(ids.prefix(1)) + remaining + Array(ids.suffix(1))
        }
        return ids + remaining
    }
}

extension ReaderDraft {
    private func ranking(_ spec: RankSpec) throws -> AnswerPayload? {
        var rows: [JSONValue] = []
        for set in spec.sets {
            let preference: JSONValue
            if flag("tie:\(set.id)").wrappedValue {
                preference = .object(["kind": .string("noPreference")])
            } else {
                let ids = order(set)
                guard ids.count == set.variants.count else { continue }
                preference = try .object([
                    "kind": .string("ordered"), "variantIds": JSONValue(encoding: ids),
                ])
            }
            rows.append(.object(["setId": .string(set.id), "preference": preference]))
        }
        return try study("rank", rows: rows, total: spec.sets.count)
    }

    func rating(_ item: StudyItem) -> Binding<String> {
        value("rating:\(item.id)", digest: item.attachmentDigest)
    }

    private func ratings(_ spec: RateSpec) throws -> AnswerPayload? {
        var rows: [JSONValue] = []
        for item in spec.items {
            let choice = rating(item).wrappedValue
            guard !choice.isEmpty else { continue }
            let evaluation: JSONValue
            switch choice {
            case "skip": evaluation = .object(["kind": .string("skippedNegative")])
            case "broken":
                let reason = value("reason:\(item.id)", digest: item.attachmentDigest).wrappedValue
                guard !reason.isBlank else { return nil }
                evaluation = .object(["kind": .string("broken"), "reason": .string(reason)])
            default:
                evaluation = .object([
                    "kind": .string("rated"), "valueId": .string(String(choice.dropFirst())),
                ])
            }
            rows.append(.object(["itemId": .string(item.id), "evaluation": evaluation]))
        }
        return try study("rate", rows: rows, total: spec.items.count)
    }

    private func study(_ kind: String, rows: [JSONValue], total: Int) throws -> AnswerPayload? {
        let result: JSONValue
        if flag("earlyStop").wrappedValue {
            guard !feedback.isBlank else { return nil }
            result = .object([
                "kind": .string("earlyStop"), "observations": .array(rows),
                "feedback": .string(feedback),
            ])
        } else {
            guard rows.count == total else { return nil }
            result = .object([
                "kind": .string("complete"), kind == "rate" ? "ratings" : "rankings": .array(rows),
            ])
        }
        return try decodeFields(["kind": .string(kind), "result": result])
    }

    private func checks(_ spec: BuildCheckSpec) throws -> AnswerPayload? {
        let build = value("observedBuild").wrappedValue
        let disposition = value("disposition").wrappedValue
        guard !build.isBlank, !disposition.isEmpty else { return nil }
        var rows: [JSONValue] = []
        for check in spec.checks {
            let status = value("check:\(check.id)").wrappedValue
            if disposition == "approved", status != "pass" {
                return nil
            }
            rows.append(.object([
                "id": .string(check.id), "result": .string(status.isEmpty ? "untouched" : status),
                "note": .string(value("note:\(check.id)").wrappedValue),
                "attachmentIds": .array([]),
            ]))
        }
        return try .buildCheck(decodeFields([
            "observedBuild": .string(build), "checks": .array(rows),
            "disposition": .string(disposition),
        ]))
    }
}

func decodeFields<T: Decodable>(_ fields: [String: JSONValue]) throws -> T {
    try JSONDecoder().decode(T.self, from: JSONEncoder().encode(fields))
}

extension String {
    var isBlank: Bool {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
