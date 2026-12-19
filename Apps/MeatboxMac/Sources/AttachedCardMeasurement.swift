import MeatboxCore
import SwiftUI

struct AttachedCardMeasurement: View {
    let request: DecisionRequest
    let detail: RequestDetailPresentation
    let card: DecisionCardPresentation?
    let draft: Bool

    static func measure(
        request: DecisionRequest, detail: RequestDetailPresentation,
        geometry: NotchGeometry, ear: CGFloat, draft: Bool
    ) -> NotchGeometry.Visit {
        let card = detail.card
        let layout = card?.attachedSize(ear: ear) ?? .ordinary
        let width = min(geometry.available.width, layout.width)
        let content = Self(request: request, detail: detail, card: card, draft: draft)
            .font(Appearance.body)
            .environment(\.palette, .attached)
            .environment(\.colorScheme, .dark)
            .frame(width: max(0, width - 2 * ear))
            .fixedSize(horizontal: false, vertical: true)
        let height = NSHostingView(rootView: content).fittingSize.height
        return .init(usableWidth: geometry.available.width - 2 * ear, layout: layout,
                     measuredHeight: height)
    }

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 44)
            ProjectLine(request: request, draft: draft,
                        conversation: ConversationLink(request: request, window: { nil }))
            ReaderDivider()
            VStack(alignment: .leading, spacing: 20) {
                if let card, detail.status.editable {
                    MacDecisionHeader(request: card.request)
                    if let conflict = detail.conflict {
                        NotSentNotice(code: conflict).padding(10)
                    }
                    if let item = card.evidence.supplementary.first {
                        VStack(spacing: 0) {
                            EvidenceHeading(item: item, blind: request.blinded, expand: {})
                            Color.clear.frame(height: ReaderMeasurements.maximum)
                        }
                    }
                    controls(card)
                    DecisionBackground(request: card.request)
                } else {
                    receipt
                }
            }
            .readerTypography(.dark)
            .padding(.horizontal, Appearance.inset).padding(.vertical, 16)
            footer
        }
    }

    @ViewBuilder private func controls(_ card: DecisionCardPresentation) -> some View {
        switch card.request.interaction {
        case let .choice(spec):
            if card.request.reviewsVisually {
                Color.clear.frame(height: Appearance.comparisonHeight(
                    NotchGeometry.visualHeightRange.upperBound
                ))
            }
            OptionsGroup(options: spec.options(selected: nil), select: { _ in })
            OptionalAddonsSection(scopes: spec.optionalScopes) { _ in .constant(false) }
            UnifiedNoteField(text: .constant(""), spec: spec)
            Color.clear.frame(height: Appearance.target)
        case let .response(spec):
            SuggestedReplies(steps: spec.suggestedNextSteps ?? [], text: .constant(""))
            UnifiedNoteField(text: .constant(""), hint: spec.promptHint)
            Color.clear.frame(height: Appearance.target)
            if spec.allowWrapUp == true {
                Toggle("Wrap up", isOn: .constant(false))
            }
        case .permission:
            if let review = try? PermissionReviewModel(card.request) {
                PermissionHeroCard(review: review)
                PermissionTermsGroup(rows: review.rows)
                VerificationDetailsDisclosure(review: review)
                PermissionActions(secondary: "Decline", role: .destructive, cancel: {},
                                  primary: "Review & authorize", proceed: {})
            }
        case let .buildCheck(spec):
            let document = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
            VStack(alignment: .leading, spacing: 16) {
                BuildEntry(engine: DeviceCheckEngine(spec: spec, document: document),
                           observed: .constant(""), writable: true)
                ForEach(spec.checks, id: \.id) { check in
                    VStack(alignment: .leading, spacing: 8) {
                        BuildResultFields(item: check, status: .constant(.untouched),
                                          note: .constant(""), enabled: false)
                    }.insetOptionSurface()
                }
                Color.clear.frame(height: Appearance.actionHeight)
            }
        default:
            Color.clear.frame(height: Appearance.evidenceHeight)
        }
    }

    @ViewBuilder private var receipt: some View {
        if let card {
            IdentityHeader(request: card.request, receipt: true)
        }
        VStack(alignment: .leading, spacing: 8) {
            ReceiptHeadline(detail: detail)
            if let delivery = detail.delivery {
                StatusPill(status: delivery)
            }
            ForEach(detail.facts.indices.dropFirst(), id: \.self) { Text(detail.facts[$0]) }
        }.padding(16)
        if let card {
            DecisionTerms(request: card.request)
            DecisionBackground(request: card.request)
            if !detail.options.isEmpty {
                OptionsGroup(options: detail.options)
            }
            if !card.request.evidence.attachments.isEmpty {
                Color.clear.frame(height: ReaderMeasurements.maximum)
            }
        }
    }

    @ViewBuilder private var footer: some View {
        if detail.status.editable {
            switch request.interaction {
            case .choice, .response:
                let document = DraftDocument(
                    request: request,
                    updatedAt: request.revision.updatedAt
                )
                DecisionButtons(correcting: false, enabled: false,
                                hint: document.sendHint(for: request, correcting: false),
                                cancel: {}, send: {})
                    .padding(.horizontal, Appearance.inset).padding(.vertical, 10)
            default: EmptyView()
            }
        } else if detail.canChange {
            Color.clear.frame(height: 52)
        }
    }
}
