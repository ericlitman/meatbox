import MeatboxCore
import SwiftUI

struct ComparisonReview: View {
    let request: DecisionRequest
    let attachments: AttachmentStore
    let writable: Bool
    let draft: VisualDraft?
    let save: (VisualDraft) -> Void
    @Binding var viewport: DraftViewport
    var offer: (AnswerPayload?) -> Void = { _ in }
    var receipt = false

    private var annotations: VisualAnnotationStore? {
        guard var annotations = VisualAnnotationStore(request: request) else { return nil }
        if let draft {
            annotations.restore(draft)
        }
        return annotations
    }

    var body: some View {
        if let annotations {
            ReviewBody(request: request, annotations: annotations, attachments: attachments,
                       writable: writable, draft: draft, save: save, viewport: $viewport,
                       offer: offer, receipt: receipt)
                .id(DraftOwner(accountId: request.authority.recipientId,
                               requestId: request.identity.requestId,
                               attachments: ObjectIdentifier(attachments)))
        }
    }
}

private struct ReviewBody: View {
    let request: DecisionRequest
    let writable: Bool
    let draft: VisualDraft?
    let save: (VisualDraft) -> Void
    @Binding var viewport: DraftViewport
    let receipt: Bool
    let offer: (AnswerPayload?) -> Void
    @State private var review: VisualReview
    @State private var now = Date()

    init(
        request: DecisionRequest, annotations: VisualAnnotationStore,
        attachments: AttachmentStore, writable: Bool, draft: VisualDraft?,
        save: @escaping (VisualDraft) -> Void, viewport: Binding<DraftViewport>,
        offer: @escaping (AnswerPayload?) -> Void, receipt: Bool
    ) {
        self.request = request
        self.writable = writable
        self.draft = draft
        self.save = save
        _viewport = viewport
        self.offer = offer
        self.receipt = receipt
        _review = State(initialValue: VisualReview(annotations: annotations,
                                                   attachments: attachments,
                                                   viewport: viewport.wrappedValue))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if review.annotations.manifest != nil {
                ManifestInspector(review: review)
            }
            alignment.font(Appearance.metadata)
            if !review.frames.isEmpty {
                if receipt {
                    ReceiptEvidence(review: review)
                } else {
                    PlatformComparison(review: review)
                }
            }
            if editable {
                let extras = extraChoices
                ForEach(extras.indices, id: \.self) { index in
                    ChoiceButton(review: review, choice: extras[index])
                }
                ReviewFooter(review: review)
            }
        }
        .id(ObjectIdentifier(review))
        .onChange(of: review.viewport) { _, next in
            guard editable, !review.dragging else { return }
            persist(next)
        }
        .onChange(of: review.dragging) {
            if editable, !review.dragging {
                persist(review.viewport)
            }
        }
        .onChange(of: editable, initial: true) { review.editable = editable }
        .onChange(of: editable ? review.answer.map(AnswerPayload.choice) : nil, initial: true) {
            offer($1)
        }
        .onChange(of: review.annotations.draft) { _, draft in
            if editable {
                save(draft)
            }
        }
        .onChange(of: draft) { _, draft in
            guard let draft = draft ?? VisualAnnotationStore(request: request)?.draft,
                  draft != review.annotations.draft else { return }
            review.annotations.restore(draft)
        }
        .task(id: request.revision.expiresAt) {
            now = Date()
            guard let deadline = request.revision.expiresAt?.date else { return }
            while now < deadline {
                try? await Task.sleep(for: .seconds(deadline.timeIntervalSince(now)))
                guard !Task.isCancelled else { return }
                now = Date()
            }
            review.annotations.endNoteEdit()
        }
        .task(id: request) {
            if !review.annotations.reviews(request) {
                var annotations = review.annotations
                annotations.revise(request)
                review = VisualReview(annotations: annotations, attachments: review.attachments)
                review.editable = editable
            }
            if !review.accepts(request) {
                review.annotations.endNoteEdit()
            }
            await review.verify()
        }
    }

    private func persist(_ next: DraftViewport) {
        var next = next
        next.scrollAnchor = viewport.scrollAnchor
        viewport = next
    }

    private var editable: Bool {
        writable && (review.accepts(request, at: now) || request.revision.state == .answered)
    }

    private var extraChoices: [Choice] {
        let framed = review.frames.flatMap(\.sources).map(\.candidateId)
        return review.choices.filter { choice in
            !framed.contains { $0.utf8.elementsEqual(choice.id.utf8) }
        }
    }

    @ViewBuilder private var alignment: some View {
        switch review.alignment {
        case .exactMatch: EmptyView()
        case .scaledSameAspect:
            Label("Different pixel sizes · same aspect ratio", systemImage: "aspectratio")
        case let .mismatchedDimensions(details):
            let sizes = details.map { "\($0.label) \($0.widthPx)×\($0.heightPx)" }
            Label("Different aspect ratios · \(sizes.joined(separator: ", "))",
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        }
    }
}
