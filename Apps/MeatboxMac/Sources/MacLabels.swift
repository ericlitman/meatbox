import MeatboxCore

extension DecisionRequest {
    func viewable(_ id: AttachmentId?) -> Attachment? {
        guard let id, let attachment = evidence.attachments.first(where: { $0.id == id }),
              !blinded || attachment.blindSafe else { return nil }
        return attachment
    }

    var supplementary: [Attachment] {
        let attachments = evidence.attachments
        let inline: [AttachmentId?] = switch interaction {
        case let .rank(spec): spec.sets.flatMap(\.variants).flatMap { inlined($0) }
        case let .rate(spec): spec.items.flatMap { inlined($0) }
        case let .choice(spec):
            spec.choices.flatMap(\.attachmentIds)
                + (spec.comparisonManifest?.pairs ?? []).flatMap {
                    [$0.beforeAttachmentId, $0.afterAttachmentId]
                }.filter { viewable($0)?.mediaType.hasPrefix("image/") != false }
        default: []
        }
        let placed = Set(inline.compactMap(\.self))
        return attachments.filter { !placed.contains($0.id) && (!blinded || $0.blindSafe) }
    }

    private func inlined(_ sample: StudyItem) -> [AttachmentId?] {
        let transcript = evidence.attachments.first { $0.id == sample.attachmentId }?
            .transcriptAttachmentId
        return [sample.attachmentId, transcript]
    }
}
