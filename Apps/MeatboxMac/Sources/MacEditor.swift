import MeatboxCore
import SwiftUI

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

    var viewport: Binding<DraftViewport> {
        Binding(get: { review.viewport }, set: { value in
            guard writable, value != review.viewport else { return }
            review.viewport = value
            guard !review.correcting else { return }
            do {
                try store.engine.drafts.saveViewport(value, for: review.document)
            } catch { review.problem = error.localizedDescription }
        })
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

    var choiceIds: [String] {
        guard case let .choice(spec) = request.interaction else { return [] }
        return visual ? review.choiceOrder : spec.orderedChoices.map(\.id)
    }

    var selectedChoice: String? {
        visual ? review.document.visualDraft?.selectedChoiceId : review.document.selectedChoiceId
    }

    func choose(_ choice: String?) {
        edit { document in
            document.selectedChoiceId = choice
            guard request.reviewsVisually, var annotations = VisualAnnotationStore(request: request)
            else { return }
            if let saved = document.visualDraft {
                annotations.restore(saved)
            }
            annotations.select(choice)
            document.setVisualDraft(annotations.draft)
        }
    }

    var replyText: Binding<String> {
        Binding(get: { review.document.replyText ?? "" }, set: { text in
            edit { $0.replyText = text }
        })
    }

    var subset: Binding<Set<String>> {
        Binding(get: { Set(review.document.scopeExtensions) }, set: { selected in
            guard case let .subset(spec) = request.interaction else { return }
            edit { $0.scopeExtensions = spec.items.map(\.id).filter(selected.contains) }
        })
    }

    func adopt(_ branch: DraftBranch) {
        guard edit({ $0.restore(branch.draft) }) else { return }
        review.session?.reload()
    }

    var selections: Binding<MacSelections> {
        Binding(get: { review.selections }, set: { next in
            guard writable else { return }
            do {
                try review.save(next)
            } catch { review.problem = error.localizedDescription }
        })
    }

    func perform(
        _ action: @escaping (InboxActionController) async throws -> Void,
        committed: @escaping () -> Void = {}
    ) {
        guard ownsLease, !review.busy, supported else { return }
        review.busy = true
        review.problem = nil
        Task {
            defer {
                review.busy = false
                surface.workspace.coordinator?.updateAttention()
            }
            var failure: (any Error)?
            do { try await store.perform(action, committed: committed) } catch { failure = error }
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
        guard surface.selection == id, writable,
              review.replyFiles.ready(review.document, for: request) else { return }
        guard !embedsSubmission else {
            let (answer, correcting) = (review.primary, review.correcting)
            guard let answer else { return }
            Task {
                await review.studySession?.flush()
                submit(answer, correcting: correcting)
            }
            return
        }
        if let answer {
            submit(answer, correcting: review.correcting)
        }
    }

    var answer: AnswerPayload? {
        guard review.replyFiles.ready(review.document, for: request) else { return nil }
        if embedsSubmission {
            return review.primary
        }
        return review.document.reply(for: request, wrapUp: review.selections.wrapUp)
    }

    var sendable: Bool {
        answer != nil && review.replaced == nil
    }

    func submit(_ answer: AnswerPayload, correcting: Bool) {
        let target = request
        guard !pending, !expired, !correcting || request.changesAnswer(answer) else { return }
        guard correcting == review.correcting, review.replaced == nil else {
            review.problem = "This answer changed while sending. Review it and send again."
            return
        }
        let (base, earlier, earlierUnfiltered) = (
            correcting ? review.base : nil, store.projection, store.unfilteredProjection
        )
        perform { try await $0.submit(answer, for: target, correcting: base) } committed: {
            surface.workspace.coordinator?.panel.advance(
                store.projection.destination(
                    afterAnswering: id, correcting: correcting, from: earlier,
                    unfiltered: store.unfilteredProjection, earlierUnfiltered: earlierUnfiltered
                ),
                answered: id, in: store
            )
        }
    }
}

extension Binding where Value == String? {
    var text: Binding<String> {
        Binding<String>(get: { wrappedValue ?? "" }, set: { wrappedValue = $0.isEmpty ? nil : $0 })
    }
}
