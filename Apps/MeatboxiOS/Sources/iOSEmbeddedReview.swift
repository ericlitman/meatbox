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
        switch request.interaction {
        case .choice: !embeds
        case .response, .subset: true
        default: false
        }
    }

    @ViewBuilder var embedded: some View {
        switch request.interaction {
        case .choice:
            if let files {
                ComparisonReview(request: request, attachments: files, writable: editable,
                                 onSend: { submit(.choice($0)) }, onAskBack: { asking = true })
            }
        case .permission: permission.containerRelativeFrame(.vertical)
        case let .subset(spec):
            SubsetSelectioniOSView(spec: spec, selected: selection(spec),
                                   recheck: { submit(.subset($0)) })
                .disabled(!editable)
                .containerRelativeFrame(.vertical)
        default: study.containerRelativeFrame(.vertical)
        }
    }

    @ViewBuilder private var study: some View {
        if let session {
            switch request.interaction {
            case .buildCheck:
                if let transport {
                    DeviceCheckiOSView(request: request, session: session,
                                       store: store.engine.drafts, transport: transport,
                                       submit: { try await send($0) })
                } else {
                    Label("Pair an account to run device checks", systemImage: "iphone")
                }
            case .rank:
                if let files {
                    BlindStudyView(request: request, store: files, session: session,
                                   submit: { submit($0) })
                }
            default:
                if let files {
                    MediaReviewView(request: request, store: files, session: session,
                                    submit: { submit($0) })
                }
            }
        } else {
            Label("Couldn’t open the saved draft.", systemImage: "exclamationmark.triangle")
        }
    }

    @ViewBuilder private var permission: some View {
        if let review = try? PermissionReviewModel(request) {
            PermissionReviewiOSView(
                context: PermissionContext(review: review,
                                           account: store.engine.drafts.account.accountId,
                                           online: store.freshness == .live, revoked: false),
                actions: InboxActionController(engine: store.engine),
                refresh: { try await store.refresh() }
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

    private func send(_ answer: AnswerPayload) async throws {
        let target = request
        let correction = correcting || target.revision.state == .answered
        try await store.perform { actions in
            if correction {
                try await actions.correct(answer, for: target)
            } else {
                try await actions.answer(answer, for: target)
            }
        }
        correcting = false
    }

    private func submit(_ answer: AnswerPayload) {
        Task {
            do {
                try await send(answer)
            } catch {
                draft.report(error)
            }
        }
    }
}
