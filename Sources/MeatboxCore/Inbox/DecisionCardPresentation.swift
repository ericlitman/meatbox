import Foundation

public extension RequestDetailPresentation {
    var card: DecisionCardPresentation? {
        original.map { DecisionCardPresentation($0) }
    }
}

public struct DecisionCardPresentation: Sendable {
    public enum Composition: Sendable {
        case advisoryChoice, beforeAfter, visualAlternatives, htmlBrief, permission, openResponse
    }

    public let request: DecisionRequest
    public let evidence: EvidenceLayout

    public init(_ request: DecisionRequest, comparing: Bool = true) {
        self.request = request
        evidence = EvidenceLayout(request, comparing: comparing)
    }

    public var hasEvidence: Bool {
        !request.evidence.attachments.isEmpty || !evidence.choices.isEmpty || request
            .reviewsVisually
    }

    public var composition: Composition? {
        switch request.interaction {
        case .permission: return .permission
        case let .choice(spec):
            if spec.comparisonManifest != nil {
                return .beforeAfter
            }
            if request.reviewsVisually {
                return .visualAlternatives
            }
            return evidence.hasBrief ? .htmlBrief : .advisoryChoice
        case .response: return evidence.hasBrief ? .htmlBrief : .openResponse
        default: return nil
        }
    }

    public struct ChoiceEvidence: Sendable {
        public let id: AttachmentId
        public let labels: [String]
        public let item: Attachment?
        public let transcript: Attachment?
    }

    public struct EvidenceLayout: Sendable {
        public let supplementary: [Attachment]
        public let choices: [ChoiceEvidence]
        public let comparisonIDs: Set<AttachmentId>
        public let frameCount: Int
        fileprivate let hasBrief: Bool
        fileprivate let minimumWidth: CGFloat

        public var unresolvedChoiceAttachmentIDs: [AttachmentId] {
            choices.filter { $0.item == nil }.map(\.id)
        }

        init(_ request: DecisionRequest, comparing: Bool) {
            let visible = request.evidence.attachments.filter { !request.blinded || $0.blindSafe }
            hasBrief = visible.contains(where: \.isHTML)
            minimumWidth = CGFloat(visible.compactMap { $0.webBrief?.minimumWidthPt }.max() ?? 0)
            func item(_ id: AttachmentId?) -> Attachment? {
                visible.first { $0.id == id }
            }
            var placed = Set(request.receiptSamples.map(\.item.attachmentId))
            if request.blinded {
                placed.formUnion(placed.compactMap { item($0)?.transcriptAttachmentId })
            }
            if case let .choice(spec) = request.interaction {
                let ordered = spec.orderedChoices
                let pairs = spec.comparisonManifest?.pairs ?? []
                let paired = Set(pairs.flatMap {
                    [$0.beforeAttachmentId, $0.afterAttachmentId].compactMap(\.self)
                })
                var seen = Set<AttachmentId>()
                let ids = ordered.flatMap(\.attachmentIds).filter { seen.insert($0).inserted }
                choices = ids.map { id in
                    let owners = ordered.filter { $0.attachmentIds.contains(id) }
                    let attachment = item(id)
                    return ChoiceEvidence(
                        id: id,
                        labels: owners.map(\.displayLabel),
                        item: attachment,
                        transcript: item(attachment?.transcriptAttachmentId)
                    )
                }
                let images = paired.union(ids)
                    .filter { item($0)?.mediaType.hasPrefix("image/") != false }
                comparisonIDs = comparing && request.reviewsVisually ? images : []
                frameCount = (pairs.isEmpty ? 0 : 2) + images.subtracting(paired).count
                placed.formUnion(ids)
                placed.formUnion(choices.compactMap(\.transcript?.id))
            } else {
                choices = []
                comparisonIDs = []
                frameCount = 0
            }
            placed.formUnion(comparisonIDs)
            supplementary = visible.filter { !placed.contains($0.id) }
        }
    }

    public var prioritizesEvidence: Bool {
        switch request.interaction {
        case .rank, .rate: true
        default:
            composition == .htmlBrief || evidence.supplementary.contains { item in
                let type = BlindMetadataSanitizer.mimeType(item.mediaType)
                return item.isHTML || type.hasPrefix("image/") || type.hasPrefix("video/")
            }
        }
    }

    public struct AttachedSize: Sendable {
        public static let ordinary = Self(body: .detail, width: NotchGeometry.detailWidth,
                                          heightRange: NotchGeometry.ordinaryHeightRange)
        public let body: NotchGeometry.Body
        public let width: CGFloat
        public let heightRange: ClosedRange<CGFloat>

        public func size(measuredHeight: CGFloat) -> CGSize {
            CGSize(width: width, height: min(heightRange.upperBound,
                                             max(heightRange.lowerBound, ceil(measuredHeight))))
        }
    }

    public func attachedSize(ear: CGFloat) -> AttachedSize {
        let margins = 2 * (DesignTokens.readerInset + ear)
        let wide: Bool = switch request.interaction {
        case .rank, .rate: true
        default: request.reviewsVisually || evidence.minimumWidth + margins > NotchGeometry
            .detailWidth
        }
        let heights = wide ? NotchGeometry.visualHeightRange : NotchGeometry.ordinaryHeightRange
        let range = composition == .beforeAfter && request.revision.state == .open
            ? heights.lowerBound ... .greatestFiniteMagnitude
            : prioritizesEvidence ? heights.lowerBound ... 820 : heights
        guard wide else {
            return AttachedSize(body: .detail, width: NotchGeometry.detailWidth, heightRange: range)
        }
        let bounds = NotchGeometry.visualWidthRange
        let comparison = ComparisonLayout.requiredWidth(count: evidence.frameCount)
        let evidenceWidth = composition == .beforeAfter
            ? max(ComparisonLayout.pairImageMaxWidth, comparison)
            : comparison
        let width = max(evidenceWidth, evidence.minimumWidth) + margins
        return AttachedSize(
            body: .wide,
            width: min(bounds.upperBound, max(bounds.lowerBound, width)),
            heightRange: range
        )
    }

    public static func inspectorSize(minimumWidth: CGFloat, visible: CGSize?) -> CGSize {
        let ideal = CGSize(width: max(960, minimumWidth + 64), height: 740)
        guard let visible else { return ideal }
        return CGSize(width: min(visible.width, ideal.width),
                      height: visible.height > 48 ? visible.height - 48 : visible.height)
    }

    public static func evidencePreviewHeight(
        viewport: CGFloat, decisionEnd: CGFloat, previews: [CGRect],
        minimum: CGFloat, maximum: CGFloat, prioritize: Bool = false
    ) -> CGFloat {
        guard viewport > 0 else { return maximum }
        let before = previews.filter { $0.minY < decisionEnd }
        guard !before.isEmpty else { return maximum }
        let reserved = decisionEnd - before.reduce(0) { $0 + $1.height }
        let share = ((viewport - reserved) / CGFloat(before.count)).rounded(.down)
        if prioritize {
            return min(maximum, max(200, share))
        }
        return share >= minimum ? min(maximum, share) : 0
    }
}
