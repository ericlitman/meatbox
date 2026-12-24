import MeatboxCore
import SwiftUI

struct AttachedCardMeasurement: View {
    let request: DecisionRequest
    let detail: RequestDetailPresentation
    let card: DecisionCardPresentation?
    let draft: DraftNotice?
    let columns: Bool

    static func measure(
        request: DecisionRequest, detail: RequestDetailPresentation,
        geometry: NotchGeometry, ear: CGFloat, draft: DraftNotice?
    ) -> NotchGeometry.Visit {
        let card = detail.card
        let layout = card?.attachedSize(ear: ear) ?? .ordinary
        let width = min(geometry.available.width, layout.width)
        let content = Self(request: request, detail: detail, card: card, draft: draft,
                           columns: width - 2 * ear >= 900 && card?.request.reviewsVisually == true)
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
                        conversation: ConversationLink(request: request, window: { nil },
                                                       launch: { throw CancellationError() }))
            ReaderDivider()
            VStack(alignment: .leading, spacing: 16) {
                if let card, detail.status.editable {
                    MacDecisionHeader(request: card.request)
                    if let conflict = detail.conflict {
                        NotSentNotice(code: conflict).padding(10)
                    }
                    supplementary(card)
                    controls(card)
                    ChoiceEvidenceSection(layout: card.evidence) { placeholder($0, card: card) }
                    ClarificationList(request: card.request)
                    DecisionBackground(request: card.request)
                } else {
                    receipt
                }
            }
            .readerTypography(.dark)
            .padding(.horizontal, Appearance.inset).padding(.top, 16)
            .padding(.bottom, detail.status.editable ? 16 : 24)
            footer
        }
    }

    private func supplementary(_ card: DecisionCardPresentation) -> some View {
        SupplementaryEvidenceSection(items: card.evidence.supplementary) {
            placeholder($0, card: card)
        }
    }

    @ViewBuilder private func placeholder(
        _ item: Attachment, card: DecisionCardPresentation
    ) -> some View {
        let blind = card.request.blinded
        if case let .missing(reason) = item.availability {
            EvidenceProblem(item: item, blind: blind,
                            message: blind ? "Missing evidence" : reason.reason)
        } else {
            VStack(spacing: 0) {
                EvidenceHeading(item: item, blind: blind, expand: {})
                Color.clear.frame(height: previewHeight(item))
            }
        }
    }

    private func previewHeight(_ item: Attachment) -> CGFloat {
        guard item.isTextEvidence, case let .present(media) = item.availability else {
            return ReaderMeasurements.maximum
        }
        let lines = ceil(CGFloat(media.byteSize.value) / 66)
        let estimate = 24 + lines * 20
        return min(ReaderMeasurements.maximum, max(ReaderMeasurements.minimumText, estimate))
    }

    @ViewBuilder private func visualPlaceholder(
        _ card: DecisionCardPresentation, manifest: ComparisonManifest?
    ) -> some View {
        if card.composition == .beforeAfter, let manifest {
            let evidence = card.request.evidence
            let engine = ComparisonManifestEngine(manifest: manifest, evidence: evidence)
            if engine.showsExceptionsFilter {
                Color.clear.frame(height: Appearance.target)
            }
            if engine.visiblePairs.count > 1 {
                Color.clear.frame(height: Appearance.target)
            }
            let ratio = aspectRatio(engine.visiblePairs.first, in: evidence)
            Color.clear.frame(height: 48 + CGFloat(
                ComparisonLayout.pairImageSize(containerWidth: 800, aspectRatio: ratio,
                                               availableHeight: nil, phone: false).height
            ))
        } else {
            Color.clear.frame(height: Appearance.comparisonHeight(
                NotchGeometry.visualHeightRange.upperBound
            ))
        }
    }

    private func aspectRatio(_ pair: ComparisonPair?, in evidence: Evidence) -> Double {
        let ids = [pair?.afterAttachmentId, pair?.beforeAttachmentId].compactMap(\.self)
        let items = ids.compactMap { id in evidence.attachments.first { $0.id == id } }
        return items.lazy.compactMap { item in
            guard let width = item.widthPx, let height = item.heightPx, height > 0 else {
                return nil
            }
            return Double(width) / Double(height)
        }.first ?? 1.6
    }

    @ViewBuilder private func controls(_ card: DecisionCardPresentation) -> some View {
        switch card.request.interaction {
        case let .choice(spec):
            if card.request.reviewsVisually {
                visualPlaceholder(card, manifest: spec.comparisonManifest)
            }
            OptionsGroup(options: spec.options(selected: nil), select: { _ in })
            OptionalAddonsSection(scopes: spec.optionalScopes) { _ in .constant(false) }
            UnifiedNoteField(text: .constant(""), spec: spec)
            Color.clear.frame(height: Appearance.actionHeight)
        case let .response(spec):
            SuggestedReplies(steps: spec.suggestedNextSteps ?? [], text: .constant(""))
            UnifiedNoteField(text: .constant(""), hint: spec.promptHint)
            Color.clear.frame(height: Appearance.actionHeight)
            if spec.allowWrapUp == true {
                Toggle("Wrap up", isOn: .constant(false))
            }
        case .permission:
            if let review = try? PermissionReviewModel(card.request) {
                PermissionHeroCard(review: review)
                PermissionTermsGroup(rows: review.rows)
                VerificationDetailsDisclosure(review: review)
            }
        case let .buildCheck(spec):
            let document = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
            VStack(alignment: .leading, spacing: 16) {
                BuildEntry(engine: DeviceCheckEngine(spec: spec, document: document),
                           observed: .constant(""), writable: true)
                ForEach(spec.checks, id: \.id) { check in
                    VStack(alignment: .leading, spacing: 8) {
                        BuildResultFields(
                            heading: spec.heading(for: check, in: request),
                            status: .constant(.untouched),
                            note: .constant(""),
                            enabled: false
                        )
                    }.insetOptionSurface()
                }
            }
        case .rank, .rate:
            Color.clear.frame(height: Appearance.evidenceHeight + ReaderMeasurements.maximum)
        default:
            Color.clear.frame(height: Appearance.evidenceHeight)
        }
    }

    private var receipt: some View {
        let layout = columns ? AnyLayout(HStackLayout(alignment: .top, spacing: 24)) :
            AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
        return layout {
            VStack(alignment: .leading, spacing: 16) { receiptDetails }
                .frame(maxWidth: .infinity, alignment: .leading)
            if let card, card.hasEvidence {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Evidence").sectionLabelStyle()
                    if card.request.reviewsVisually {
                        Color.clear.frame(height: Appearance.evidenceHeight)
                        Text("Your choice").font(Appearance.metadata)
                        if card.evidence.frameCount > 1 {
                            Text("Other options").sectionLabelStyle().padding(.top, 12)
                            ReceiptAlternative(label: "Option", media: nil, files: nil)
                        }
                    }
                    ChoiceEvidenceSection(layout: card.evidence) { placeholder($0, card: card) }
                    supplementary(card)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder private var receiptDetails: some View {
        if let card {
            IdentityHeader(request: card.request, receipt: true)
        }
        VStack(alignment: .leading, spacing: 8) {
            ReceiptHeadline(detail: detail)
            if let delivery = detail.delivery {
                StatusPill(status: delivery)
            }
            ForEach(detail.facts.indices.dropFirst(), id: \.self) { Text(detail.facts[$0]) }
            ForEach(detail.record?.submission.answer.replyAttachments ?? [], id: \.digest) { file in
                ReplyFileLabel(file: file, files: nil)
            }
        }.padding(16)
        ReceiptTerms(request: request, detail: detail)
        if card != nil, !detail.options.isEmpty {
            OptionsGroup(options: detail.options)
        }
    }

    @ViewBuilder private var footer: some View {
        if detail.status.editable {
            switch request.interaction {
            case .choice, .response:
                ReaderDivider()
                let document = DraftDocument(
                    request: request,
                    updatedAt: request.revision.updatedAt
                )
                DecisionButtons(correcting: false, enabled: false,
                                hint: document.sendHint(for: request, correcting: false),
                                cancel: {}, send: {})
                    .padding(.horizontal, Appearance.inset).padding(.vertical, 10)
            case .permission:
                if (try? PermissionReviewModel(request)) != nil {
                    PermissionActions(secondary: "Decline", role: .destructive, cancel: {},
                                      primary: "Review & authorize", proceed: {})
                        .padding(.horizontal, Appearance.inset).padding(.vertical, 10)
                }
            case .buildCheck:
                Color.clear.frame(height: Appearance.actionHeight + 20)
            default: EmptyView()
            }
        } else if detail.canChange {
            Color.clear.frame(height: 52)
        }
    }
}
