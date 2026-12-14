import CryptoKit
import MeatboxCore
import SwiftUI

@MainActor @Observable
final class MacReview {
    private struct Inputs {
        var document: DraftDocument
        var selections: MacSelections
    }

    private struct Sidecar: Codable {
        var selections: MacSelections
    }

    private struct Correction {
        var inputs: Inputs
        let eventId: EventId
        let session: DraftSession
    }

    let store: InboxStore
    let id: RequestId
    let revision: UInt32
    private let snapshot: DecisionRequest
    private let file: URL?
    let session: DraftSession?
    private var local: Inputs
    private var correction: Correction?
    private var receipt: (eventId: EventId, session: DraftSession)?
    private(set) var conflicts: [DraftBranch] = []
    private var viewport = DraftViewport()
    private(set) var previous: DraftDocument?
    private(set) var previousInputs: [String] = []
    var busy = false
    var problem: String?
    var primary: AnswerPayload?

    var request: DecisionRequest {
        guard let current = store.cache.requests[id], current.revision.revision == revision else {
            return snapshot
        }
        return current
    }

    func matches(_ request: DecisionRequest, in store: InboxStore?) -> Bool {
        self.store === store && id == request.identity.requestId
            && revision == request.revision.revision
    }

    private var active: Correction? {
        guard let correction, case let .answered(record) = request.outcome,
              record.eventId == correction.eventId else { return nil }
        return correction
    }

    private var answered: Inputs? {
        guard active == nil, case let .answered(record) = request.outcome else { return nil }
        return try? recorded(record)
    }

    private func recorded(_ record: AnswerRecord) throws -> Inputs {
        var document = local.document
        document.seed(record.submission.answer, for: request)
        let selections = try MacSelections(correcting: record.submission.answer,
                                           document: &document)
        return Inputs(document: document, selections: selections)
    }

    var document: DraftDocument {
        (active?.inputs ?? answered ?? local).document
    }

    var selections: MacSelections {
        (active?.inputs ?? local).selections
    }

    var correcting: Bool {
        active != nil
    }

    var studySession: DraftSession? {
        if let active {
            return active.session
        }
        guard case let .answered(record) = request.outcome else { return session }
        return receipt.flatMap { $0.eventId == record.eventId ? $0.session : nil } ?? session
    }

    var displayedSelections: MacSelections {
        (active?.inputs ?? answered ?? local).selections
    }

    init(request: DecisionRequest, store: InboxStore, directory: URL?) throws {
        snapshot = request
        self.store = store
        let revision = request.revision.revision
        let id = request.identity.requestId
        self.id = id
        self.revision = revision
        let file = Self.file(id, revision: revision, in: directory)
        self.file = file
        session = switch request.interaction {
        case .rank, .rate, .buildCheck:
            try DraftSession(request: request, store: store.engine.drafts,
                             sync: store.engine.draftSync)
        default: nil
        }
        let saved = try Self.sidecar(at: file)
        local = Inputs(
            document: DraftDocument(request: request, updatedAt: request.revision.updatedAt),
            selections: saved?.selections ?? MacSelections()
        )
        if saved == nil, let file {
            try? JSONEncoder().encode(Sidecar(selections: MacSelections()))
                .write(to: file, options: .atomic)
        }
        let prior = revision > 1
            ? (try? Self.sidecar(at: Self.file(id, revision: revision - 1, in: directory))) : nil
        previousInputs = prior?.selections.summary ?? []
        if revision > 1 {
            previous = try? store.engine.drafts.load(id, revision: revision - 1)?.draft
        }
        try reload()
    }

    private static func file(_ id: RequestId, revision: UInt32, in directory: URL?) -> URL? {
        let key = "\(id.stringValue):\(revision)"
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory?.appending(component: "review-\(hash).json")
    }

    private static func sidecar(at file: URL?) throws -> Sidecar? {
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode(Sidecar.self, from: Data(contentsOf: file))
    }

    func reload() throws {
        if correction != nil, active == nil {
            correction = nil
        }
        if let record = try store.engine.drafts.load(id, revision: revision) {
            local.document = record.draft
            viewport = record.viewport
            conflicts = record.conflictBranches
        }
        session?.reload()
        if session != nil, case let .answered(record) = request.outcome {
            if receipt?.eventId != record.eventId {
                receipt = try (record.eventId, DraftSession(correcting: request))
            }
        } else {
            receipt = nil
        }
    }

    func mutate(from surface: UUID, _ change: (inout DraftDocument) -> Void) throws {
        if var active {
            change(&active.inputs.document)
            correction = active
            return
        }
        let now = try Timestamp(Date.now.ISO8601Format(.init(includingFractionalSeconds: true)))
        local.document = try store.edit(local.document, viewport: viewport, surface: surface) {
            let before = $0
            change(&$0)
            if $0 != before {
                $0.updatedAt = now
            }
        }
    }

    func correct() throws {
        guard case let .answered(record) = request.outcome else { return }
        correction = try Correction(inputs: recorded(record), eventId: record.eventId,
                                    session: DraftSession(correcting: request))
    }

    func cancelCorrection() {
        correction = nil
    }

    func save(_ next: MacSelections) throws {
        if var active {
            active.inputs.selections = next
            correction = active
            return
        }
        if let file {
            try JSONEncoder().encode(Sidecar(selections: next))
                .write(to: file, options: .atomic)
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
            && store.cache.requests[id]?.revision.revision == review.revision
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

    func field<Value: Sendable>(
        _ path: WritableKeyPath<DraftDocument, Value> & Sendable
    ) -> Binding<Value> {
        Binding(get: { review.document[keyPath: path] }, set: { value in
            edit { $0[keyPath: path] = value }
        })
    }

    @discardableResult
    func edit(_ change: (inout DraftDocument) -> Void) -> Bool {
        guard writable else { return false }
        do {
            try review.mutate(from: surface.id, change)
            return true
        } catch {
            review.problem = error.localizedDescription
            return false
        }
    }

    func choose(_ choice: String?) {
        guard edit({ document in
            document.selectedChoiceId = choice
            guard visual, var annotations = VisualAnnotationStore(request: request) else { return }
            if let saved = document.visualDraft {
                annotations.restore(saved)
            }
            if let choice {
                annotations.select(choice)
            }
            document.setVisualDraft(annotations.draft)
        }) else { return }
        if choice != nil, !review.selections.custom.isEmpty {
            change { $0.custom = "" }
        }
    }

    func setCustom(_ value: String) {
        guard writable else { return }
        let previous = review.selections
        var next = previous
        next.custom = value
        do {
            try review.save(next)
        } catch {
            review.problem = error.localizedDescription
            return
        }
        guard !value.isEmpty else { return }
        if !edit({ $0.selectedChoiceId = nil }) {
            try? review.save(previous)
        }
    }

    var subset: Binding<Set<String>> {
        Binding(get: { Set(review.document.scopeExtensions) }, set: { selected in
            guard case let .subset(spec) = request.interaction else { return }
            edit { $0.scopeExtensions = spec.items.map(\.id).filter(selected.contains) }
        })
    }

    func adopt(_ branch: DraftBranch) {
        guard edit({ $0 = branch.draft }) else { return }
        review.session?.reload()
        if branch.draft.selectedChoiceId != nil, !review.selections.custom.isEmpty {
            change { $0.custom = "" }
        }
    }

    func change(_ edit: (inout MacSelections) -> Void) {
        var next = review.selections
        edit(&next)
        selections.wrappedValue = next
    }

    var selections: Binding<MacSelections> {
        Binding(get: { review.displayedSelections }, set: { next in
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
            var failure: (any Error)?
            do { try await store.perform(action) } catch { failure = error }
            do { try surface.workspace.reloadReviews() } catch {
                review.problem = error.localizedDescription
            }
            switch failure {
            case nil: break
            case let InboxError.preflight(issues)?:
                review.problem = issues.map(\.message).joined(separator: " ")
            case let InboxError.invalidAction(reason)?: review.problem = reason
            case let error?:
                if !pending {
                    review.problem = error.localizedDescription
                }
            }
        }
    }

    var embedsSubmission: Bool {
        switch request.interaction {
        case .permission, .subset, .rank, .rate, .buildCheck: true
        case .choice: visual
        default: false
        }
    }

    var visual: Bool {
        request.reviewsVisually && surface.workspace.media != nil
    }

    func send() {
        guard surface.selection == id, writable else { return }
        guard !embedsSubmission else {
            let (answer, correcting) = (review.primary, review.correcting)
            guard let answer else { return }
            Task {
                await review.studySession?.flush()
                submit(answer, correcting: correcting)
            }
            return
        }
        do {
            try submit(review.selections.answer(for: request, draft: review.document),
                       correcting: review.correcting)
        } catch let InboxError.invalidAction(reason) {
            review.problem = reason
        } catch { review.problem = error.localizedDescription }
    }

    func submit(_ answer: AnswerPayload, correcting: Bool) {
        let target = request
        guard !pending, !expired else { return }
        guard correcting == review.correcting else {
            review.problem = "This answer changed while sending. Review it and send again."
            return
        }
        perform { try await $0.submit(answer, for: target, correcting: correcting) }
    }
}

extension Binding where Value == String? {
    var text: Binding<String> {
        Binding<String>(get: { wrappedValue ?? "" }, set: { wrappedValue = $0.isEmpty ? nil : $0 })
    }
}
