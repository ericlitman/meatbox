import CryptoKit
import MeatboxCore
import SwiftUI

@MainActor @Observable
final class MacReview {
    private struct Inputs {
        var document: DraftDocument
        var selections: MacSelections
    }

    private struct Correction {
        var inputs: Inputs
        let saved: AnswerPayload
    }

    let request: DecisionRequest
    let store: InboxStore
    private let file: URL?
    private var local: Inputs
    private var correction: Correction?
    private(set) var conflicts: [DraftBranch] = []
    private var viewport = DraftViewport()
    private(set) var previous: DraftDocument?
    private(set) var previousInputs: [String] = []
    var busy = false
    var problem: String?

    var id: RequestId {
        request.identity.requestId
    }

    var document: DraftDocument {
        (correction?.inputs ?? local).document
    }

    var selections: MacSelections {
        (correction?.inputs ?? local).selections
    }

    var correcting: Bool {
        correction != nil
    }

    var correctedAnswer: AnswerPayload? {
        correction?.saved
    }

    init(request: DecisionRequest, store: InboxStore, directory: URL?) throws {
        self.request = request
        self.store = store
        let revision = request.revision.revision
        let id = request.identity.requestId
        file = Self.file(id, revision: revision, in: directory)
        local = try Inputs(
            document: DraftDocument(request: request, updatedAt: request.revision.updatedAt),
            selections: Self.selections(at: file) ?? MacSelections()
        )
        if revision > 1 {
            previous = try store.engine.drafts.load(id, revision: revision - 1)?.draft
            let prior = Self.file(id, revision: revision - 1, in: directory)
            previousInputs = try Self.selections(at: prior)?.summary ?? []
        }
        try reload()
    }

    private static func file(_ id: RequestId, revision: UInt32, in directory: URL?) -> URL? {
        let key = "\(id.stringValue):\(revision)"
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory?.appending(component: "mac-\(hash).json")
    }

    private static func selections(at file: URL?) throws -> MacSelections? {
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode(MacSelections.self, from: Data(contentsOf: file))
    }

    func reload() throws {
        if let record = try store.engine.drafts.load(id, revision: request.revision.revision) {
            local.document = record.draft
            viewport = record.viewport
            conflicts = record.conflictBranches
        }
    }

    func save(_ draft: DraftDocument, from surface: UUID) throws {
        let base = document
        try mutate(from: surface) { $0.apply(draft, since: base) }
    }

    func mutate(from surface: UUID, _ change: (inout DraftDocument) -> Void) throws {
        if var active = correction {
            change(&active.inputs.document)
            correction = active
            return
        }
        let now = try Timestamp(Date.now.ISO8601Format(.init(includingFractionalSeconds: true)))
        local.document = try store.edit(local.document, viewport: viewport, surface: surface) {
            change(&$0)
            $0.updatedAt = now
        }
    }

    func correct() throws {
        guard case let .answered(record) = request.outcome else { return }
        let saved = record.submission.answer
        var document = local.document
        let selections = try MacSelections(correcting: saved, document: &document)
        correction = Correction(inputs: Inputs(document: document, selections: selections),
                                saved: saved)
    }

    func cancelCorrection() {
        correction = nil
    }

    func save(_ next: MacSelections) throws {
        if var active = correction {
            active.inputs.selections = next
            correction = active
            return
        }
        if let file {
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
        }
        local.selections = next
    }
}

@MainActor
struct MacEditor {
    let review: MacReview
    let surface: MacSurface
    var request: DecisionRequest {
        review.request
    }

    var store: InboxStore {
        review.store
    }

    var id: RequestId {
        review.id
    }

    var pending: Bool {
        store.cache.journal.contains { $0.requestId == id }
    }

    var supported: Bool {
        ContractCompatibility.checkWriteSupport(request).isEmpty
            && InteractionKind(request.interaction) != .artifact
    }

    var ownsLease: Bool {
        surface.workspace.store === store && store.editOwners[id] == surface.id
            && store.cache.requests[id] == request
    }

    var expired: Bool {
        request.revision.expiresAt.map { $0.instant <= Date() } == true
    }

    var writable: Bool {
        guard supported, ownsLease, !pending, !review.busy, !expired else { return false }
        return request.revision.state == .open ||
            (review.correcting && request.revision.state == .answered &&
                InteractionKind(request.interaction) != .permission)
    }

    var draft: Binding<DraftDocument> {
        Binding(get: { review.document }, set: { next in
            guard writable else { return }
            do {
                try review.save(next, from: surface.id)
            } catch { review.problem = error.localizedDescription }
        })
    }

    func edit(_ change: (inout DraftDocument) -> Void) {
        guard writable else { return }
        do {
            try review.mutate(from: surface.id, change)
        } catch { review.problem = error.localizedDescription }
    }

    func change(_ edit: (inout MacSelections) -> Void) {
        var next = review.selections
        edit(&next)
        selections.wrappedValue = next
    }

    var selections: Binding<MacSelections> {
        Binding(get: { review.selections }, set: { next in
            guard writable else { return }
            do {
                try review.save(next)
            } catch { review.problem = error.localizedDescription }
        })
    }

    func perform(_ action: @escaping (InboxActionController) async throws -> Void) {
        guard ownsLease, !review.busy, supported else { return }
        review.busy = true
        review.problem = nil
        Task {
            defer {
                review.busy = false
                surface.workspace.coordinator?.updateAttention()
            }
            do {
                try await store.perform(action)
                try review.reload()
            } catch let InboxError.preflight(issues) {
                review.problem = issues.map(\.message).joined(separator: " ")
            } catch let InboxError.invalidAction(reason) {
                review.problem = reason
            } catch {
                if !pending {
                    review.problem = error.localizedDescription
                }
            }
        }
    }

    func send() {
        guard writable, InteractionKind(request.interaction) != .permission else { return }
        do {
            let answer = try review.selections.answer(for: request, draft: review.document,
                                                      correcting: review.correctedAnswer)
            let correction = review.correcting
            perform { actions in
                if correction {
                    try await actions.correct(answer, for: request)
                } else {
                    try await actions.answer(answer, for: request)
                }
            }
        } catch let InboxError.invalidAction(reason) {
            review.problem = reason
        } catch { review.problem = error.localizedDescription }
    }
}

extension Binding {
    func or<T: Sendable>(_ fallback: T) -> Binding<T> where Value == T? {
        Binding<T>(get: { wrappedValue ?? fallback }, set: { wrappedValue = $0 })
    }
}

extension Binding where Value == String? {
    var text: Binding<String> {
        Binding<String>(get: { wrappedValue ?? "" }, set: { wrappedValue = $0.isEmpty ? nil : $0 })
    }
}
