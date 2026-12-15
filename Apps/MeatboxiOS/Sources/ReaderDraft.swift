import MeatboxCore
import SwiftUI

@MainActor @Observable
final class ReaderDraft {
    let store: InboxStore
    let request: DecisionRequest
    private let correcting: Bool
    private let surface = UUID()
    private var viewport = DraftViewport()
    var comparisonAnswer: AnswerPayload?

    var position: Binding<DraftViewport> {
        Binding(get: { self.viewport }, set: { next in
            self.viewport = next
            guard !self.correcting,
                  self.store.editOwners[self.document.requestId] == self.surface else { return }
            do {
                try self.store.engine.drafts.saveViewport(next, for: self.document)
            } catch { self.issue = "Couldn’t save the reading position." }
        })
    }

    private(set) var document: DraftDocument
    private(set) var recovered: [RecoveredDraft] = []
    var issue: String?

    init(store: InboxStore, request: DecisionRequest, correcting: Bool = false) {
        self.correcting = correcting
        self.store = store
        self.request = request
        document = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        if correcting, case let .answered(record) = request.outcome {
            let answer = record.submission.answer
            document.seed(answer, for: request)
            switch answer {
            case let .response(value):
                self.value("response").wrappedValue = value.text
                flag("wrapUp").wrappedValue = value.wrapUp
            case let .choice(choice):
                if let custom = choice.customResponse {
                    value("response").wrappedValue = custom
                }
            default: break
            }
        }
    }

    func load() {
        guard !correcting else { return }
        store.editHere(document.requestId, surface: surface)
        try? store.engine.drafts.remember(request)
        do {
            let drafts = store.engine.drafts
            let revision = document.baseRevision
            let saved = try drafts.load(document.requestId, revision: revision)
            if let saved {
                document = saved.draft
                viewport = saved.viewport
            }
            recovered = try drafts.recovered(document.requestId, below: revision, saved: saved)
        } catch { issue = "Couldn’t read the saved draft." }
    }

    func close() {
        guard !correcting else { return }
        store.release(document.requestId, surface: surface)
        let draft = document
        Task {
            try? await store.engine.draftSync?.sync(draft.requestId, revision: draft.baseRevision)
            try? await store.reload()
        }
    }

    func edit(_ change: (inout DraftDocument) throws -> Void) {
        do {
            if correcting {
                try change(&document)
                return
            }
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
            self.edit { $0.write(field, value) }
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

    private var choiceAnswer: AnswerPayload? {
        if let choice = document.selectedChoiceId {
            return .choose(choice, scopes: document.scopeExtensions, carrying: document)
        }
        guard !response.isBlank else { return nil }
        return .choose(nil, custom: response, scopes: document.scopeExtensions,
                       carrying: document)
    }

    func answer() -> AnswerPayload? {
        switch request.interaction {
        case .choice: return choiceAnswer
        case .response:
            guard !response.isBlank else { return nil }
            return .respond(response, wrapUp: flag("wrapUp").wrappedValue)
        default: return nil
        }
    }
}

extension ReaderDraft {
    private var anchorField: Binding<String> {
        value(DraftDocument.askBackAnchors, digest: DraftDocument.askBackAnchorDigest)
    }

    var anchors: [AttachmentId] {
        let text = anchorField.wrappedValue
        return (try? JSONDecoder().decode([AttachmentId].self, from: Data(text.utf8))) ?? []
    }

    func anchor(_ id: AttachmentId, selected: Bool) {
        var ids = anchors.filter { $0 != id }
        if selected {
            ids.append(id)
        }
        do {
            anchorField.wrappedValue = try JSONValue(encoding: ids)
                .canonicalJSON()
        } catch { issue = "Couldn’t save the shared evidence." }
    }

    func restore(_ saved: DraftDocument) {
        edit { $0.restore(saved) }
    }
}

func decodeFields<T: Decodable>(_ fields: [String: JSONValue]) throws -> T {
    try JSONDecoder().decode(T.self, from: JSONEncoder().encode(fields))
}
