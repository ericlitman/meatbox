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
    private(set) var previous: [DraftDocument] = []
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
            previous = try drafts.older(document.requestId, than: revision).map(\.draft)
        } catch { issue = "Couldn’t read the saved draft." }
        settleAskBack()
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
            let timestamp = Date().ISO8601Format(.init(includingFractionalSeconds: true))
            let updatedAt = try Timestamp(timestamp)
            document = try store.edit(document, viewport: viewport, surface: surface) { next in
                try change(&next)
                next.updatedAt = updatedAt
            }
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

    func tie(_ set: RankSet) -> Binding<Bool> {
        let field = flag("tie:\(set.id)")
        return Binding(get: { field.wrappedValue }, set: { enabled in
            field.wrappedValue = enabled
            if enabled {
                self.flag("broken:\(set.id)").wrappedValue = false
            }
        })
    }

    func broken(_ set: RankSet) -> Binding<Bool> {
        let field = flag("broken:\(set.id)")
        return Binding(get: { field.wrappedValue }, set: { enabled in
            field.wrappedValue = enabled
            if enabled {
                self.flag("tie:\(set.id)").wrappedValue = false
                self.value("rank:\(set.id)").wrappedValue = ""
            }
        })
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
            flag("broken:\(set.id)").wrappedValue = false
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
            } else if flag("broken:\(set.id)").wrappedValue {
                let reason = value("reason:\(set.id)").wrappedValue
                guard !reason.isBlank else { return nil }
                preference = .object(["kind": .string("broken"), "reason": .string(reason)])
            } else {
                let ids = order(set)
                guard ids.count == set.variants.count else { continue }
                preference = try .object([
                    "kind": .string("ordered"), "variantIds": JSONValue(encoding: ids),
                ])
            }
            rows.append(.object(["setId": .string(set.id), "preference": preference]))
        }
        return try study("rank", rows: rows, total: spec.sets.count, partial: false)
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
                guard let score = Self.score(choice) else { return nil }
                evaluation = .object(["kind": .string("rated"), "valueId": .string(score)])
            }
            rows.append(.object(["itemId": .string(item.id), "evaluation": evaluation]))
        }
        let partial = spec.completion == .allowEarlyStop
        return try study("rate", rows: rows, total: spec.items.count, partial: partial)
    }

    nonisolated static func score(_ choice: String) -> String? {
        guard choice.unicodeScalars.first == "#" else { return nil }
        return String(choice.unicodeScalars.dropFirst())
    }

    private func study(
        _ kind: String, rows: [JSONValue], total: Int, partial: Bool
    ) throws -> AnswerPayload? {
        let result: JSONValue
        if flag("earlyStop").wrappedValue {
            guard !feedback.isBlank else { return nil }
            result = .object([
                "kind": .string("earlyStop"), "observations": .array(rows),
                "feedback": .string(feedback),
            ])
        } else {
            guard rows.count == total || partial else { return nil }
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

extension ReaderDraft {
    private static let askBackAnchors = "askBack:anchors"
    private static let askBackPending = "askBack:pending"

    var anchors: [AttachmentId] {
        let text = value(Self.askBackAnchors).wrappedValue
        return (try? JSONDecoder().decode([AttachmentId].self, from: Data(text.utf8))) ?? []
    }

    func anchor(_ id: AttachmentId, selected: Bool) {
        var ids = anchors.filter { $0 != id }
        if selected {
            ids.append(id)
        }
        do {
            value(Self.askBackAnchors).wrappedValue = try JSONValue(encoding: ids).canonicalJSON()
        } catch { issue = "Couldn’t save the shared evidence." }
    }

    func askBackSent() {
        let id = document.requestId
        let queued = store.cache.journal.first {
            guard case .askBack = $0.operation else { return false }
            return $0.requestId == id
        }
        if let queued {
            value(Self.askBackPending).wrappedValue = queued.key.stringValue
        } else if store.cache.conflicts[id] == nil {
            clearAskBack()
        }
    }

    private func settleAskBack() {
        let key = value(Self.askBackPending).wrappedValue
        let cache = store.cache
        guard !key.isEmpty, !cache.journal.contains(where: { $0.key.stringValue == key })
        else { return }
        if cache.conflicts[document.requestId] == nil {
            clearAskBack()
        } else {
            value(Self.askBackPending).wrappedValue = ""
        }
    }

    private func clearAskBack() {
        let keys = [Self.askBackAnchors, Self.askBackPending]
        edit { draft in
            draft.askBackDraft = nil
            draft.items.removeAll { keys.contains($0.itemId) }
        }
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
