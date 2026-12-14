import Foundation
import MeatboxCore

extension DecisionRequest {
    var inlineAttachments: [AttachmentId] {
        let ids: [AttachmentId] = switch interaction {
        case let .rank(spec): spec.sets.flatMap(\.variants).map(\.attachmentId)
        case let .rate(spec): spec.items.map(\.attachmentId)
        case let .choice(spec): spec.choices.flatMap(\.attachmentIds)
            + (spec.comparisonManifest?.pairs ?? []).flatMap(\.attachmentIds)
        default: []
        }
        return ids + evidence.attachments.filter { ids.contains($0.id) }
            .compactMap(\.transcriptAttachmentId)
    }
}

extension ComparisonPair {
    var attachmentIds: [AttachmentId] {
        [beforeAttachmentId, afterAttachmentId].compactMap(\.self)
    }
}
