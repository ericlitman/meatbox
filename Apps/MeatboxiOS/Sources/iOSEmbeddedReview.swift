import MeatboxCore
import SwiftUI

extension IOSRequestReaderView {
    var embeds: Bool {
        switch request.interaction {
        case .permission, .subset, .rank, .rate, .buildCheck: true
        case .choice: request.reviewsVisually && files != nil
        default: false
        }
    }

    var correctable: Bool {
        switch InteractionKind(request.interaction) {
        case .permission, .artifact, .unknown: false
        default: true
        }
    }

    @ViewBuilder var embedded: some View {
        let deliver = delivery
        switch request.interaction {
        case .choice:
            if let files {
                ComparisonReview(request: request, attachments: files, writable: editable,
                                 draft: (correction?.document ?? draft.document).visualDraft,
                                 save: save, onSend: { deliver(.choice($0)) },
                                 onAskBack: { asking = true })
            }
        case .permission: permission.containerRelativeFrame(.vertical)
        case let .subset(spec):
            SubsetSelectioniOSView(spec: spec, selected: selection(spec), writable: editable,
                                   recheck: { deliver(.subset($0)) })
                .containerRelativeFrame(.vertical)
        default: study.containerRelativeFrame(.vertical)
        }
    }

    private var delivery: (AnswerPayload) -> Void {
        let (correcting, target) = (correcting, request)
        return { submit($0, for: target, correcting: correcting) }
    }

    @ViewBuilder private var study: some View {
        let (correcting, target, deliver) = (correcting, request, delivery)
        if let session = correction ?? receipt ?? session {
            switch request.interaction {
            case .buildCheck:
                DeviceCheckiOSView(request: request, session: session,
                                   store: store.engine.drafts, transport: transport,
                                   writable: editable, correcting: correcting,
                                   submit: { try await settle($0, for: target,
                                                              correcting: correcting) })
            case .rank:
                BlindStudyView(request: request, store: files, session: session,
                               writable: editable, correcting: correcting, submit: deliver)
            default:
                MediaReviewView(request: request, store: files, session: session,
                                writable: editable, correcting: correcting, submit: deliver)
            }
        } else {
            Label("Couldn’t open the saved draft.", systemImage: "exclamationmark.triangle")
        }
    }

    private func save(_ visual: VisualDraft) {
        if let correction {
            correction.update { $0.setVisualDraft(visual) }
        } else {
            draft.edit { $0.setVisualDraft(visual) }
        }
    }

    @ViewBuilder private var permission: some View {
        if let review = try? PermissionReviewModel(request) {
            PermissionReviewiOSView(
                context: PermissionContext(review: review,
                                           account: store.engine.drafts.account.accountId,
                                           online: store.freshness == .live, revoked: false),
                actions: InboxActionController(engine: store.engine),
                refresh: { try await store.refresh() },
                reload: { try await store.reload() }
            )
        } else if request.revision.state == .open {
            Label("Permission terms could not be verified", systemImage: "exclamationmark.triangle")
        }
    }

    private func selection(_ spec: SubsetSpec) -> Binding<Set<String>> {
        Binding(get: { Set(draft.document.scopeExtensions) }, set: { selected in
            draft.edit { $0.scopeExtensions = spec.items.map(\.id).filter(selected.contains) }
        })
    }

    private func send(
        _ answer: AnswerPayload, for target: DecisionRequest, correcting: Bool
    ) async throws {
        try await store.perform { try await $0.submit(answer, for: target, correcting: correcting) }
        self.correcting = false
    }

    private func settle(
        _ answer: AnswerPayload, for target: DecisionRequest, correcting: Bool
    ) async throws -> Bool {
        try await send(answer, for: target, correcting: correcting)
        let id = target.identity.requestId
        return store.cache.conflicts[id] == nil && store.cache.requests[id]?.revision.state != .open
    }

    private func submit(_ answer: AnswerPayload, for target: DecisionRequest, correcting: Bool) {
        Task {
            do {
                try await send(answer, for: target, correcting: correcting)
            } catch {
                draft.report(error)
            }
        }
    }
}
