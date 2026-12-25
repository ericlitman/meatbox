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

    @ViewBuilder var embedded: some View {
        let deliver = delivery
        switch request.interaction {
        case .choice:
            if let files {
                ComparisonReview(request: request, attachments: files, writable: editable,
                                 draft: draft.document.visualDraft,
                                 save: { visual in draft.edit { $0.setVisualDraft(visual) } },
                                 viewport: draft.position, replyText: draft.document.replyText,
                                 replyAttachments: draft.document.replyAttachments,
                                 offer: { draft.comparisonAnswer = $0 },
                                 sendMarks: !editable || correcting ? nil : send)
            }
        case .permission: permission
        case let .subset(spec):
            SubsetSelectioniOSView(
                request: request,
                spec: spec,
                selected: selection(spec),
                writable: editable,
                recheck: { answer in Task { await deliver(.subset(answer)) } }
            )
        default: study
        }
    }

    var delivery: @MainActor (AnswerPayload) async -> Void {
        let (replacing, target) = (correcting ? base : nil, request)
        return { await submit($0, for: target, correcting: replacing) }
    }

    @ViewBuilder var footer: some View {
        if kind == .buildCheck, let session = correction ?? session {
            let (replacing, target) = (correcting ? base : nil, request)
            DeviceCheckiOSFooterView(request: request, session: session, inline: inline,
                                     allowLiveActivity: allowLiveActivity,
                                     correcting: $correcting, sending: $sending,
                                     disposition: $buildDisposition, message: $buildMessage,
                                     submit: { try await settle($0, for: target,
                                                                correcting: replacing) })
        } else {
            IOSDecisionFooterView(draft: draft, request: request, embeds: embeds, inline: inline,
                                  correcting: $correcting, sending: $sending, submit: delivery)
        }
    }

    private func send(_ marks: [ImageMark]) {
        let target = request
        perform { try await $0.askBack(AskBackComposerModel(text: "", marks: marks), for: target) }
    }

    @ViewBuilder private var study: some View {
        let (correcting, deliver) = (correcting, delivery)
        let submit: (AnswerPayload) -> Void = { answer in Task { await deliver(answer) } }
        if let session = correction ?? session {
            switch request.interaction {
            case .buildCheck:
                DeviceCheckiOSView(request: request, session: session,
                                   store: store.engine.drafts, transport: transport,
                                   writable: editable, sending: sending,
                                   allowLiveActivity: allowLiveActivity)
            case .rank:
                BlindStudyView(request: request, store: files, session: session,
                               writable: editable, correcting: correcting, submit: submit)
            default:
                MediaReviewView(request: request, store: files, session: session,
                                writable: editable, correcting: correcting, submit: submit)
            }
        } else {
            Label("Couldn’t open the saved draft.", systemImage: "exclamationmark.triangle")
        }
    }

    @ViewBuilder private var permission: some View {
        if let review = try? PermissionReviewModel(request) {
            let id = request.identity.requestId
            PermissionReviewiOSView(
                context: PermissionContext(review: review,
                                           account: store.engine.drafts.account.accountId,
                                           online: store.freshness == .live, revoked: false),
                actions: InboxActionController(engine: store.engine),
                relayed: store.engine.relaysAnswers,
                refresh: { try await store.refresh() },
                reload: { try await store.reload() },
                answered: {
                    let (earlier, earlierUnfiltered) = (
                        store.projection,
                        store.unfilteredProjection
                    )
                    try? await store.reload()
                    advance(store.projection.destination(
                        afterAnswering: id, correcting: false, from: earlier,
                        unfiltered: store.unfilteredProjection, earlierUnfiltered: earlierUnfiltered
                    ))
                }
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

    private func settle(
        _ answer: AnswerPayload, for target: DecisionRequest, correcting base: EventId?
    ) async throws -> Bool {
        try await send(answer, for: target, correcting: base)
        let id = target.identity.requestId
        return store.cache.conflicts[id] == nil && store.cache.requests[id]?.revision.state != .open
    }

    private func submit(
        _ answer: AnswerPayload, for target: DecisionRequest, correcting base: EventId?
    ) async {
        do {
            try await send(answer, for: target, correcting: base)
        } catch {
            draft.report(error)
        }
    }
}
