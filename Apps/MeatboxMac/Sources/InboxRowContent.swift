import MeatboxCore
import SwiftUI

extension CardReadinessProbes {
    @MainActor static func app(
        summaries: InboxRowSummaries, attachments: AttachmentStore?
    ) -> Self {
        Self(prepareSummary: { id, store in
            await summaries.waitUntilReady(for: id, in: store)
        }, prepareThumbnail: { id, store in
            guard let files = attachments,
                  let row = store.unfilteredProjection[.toAnswer].first(where: { $0.id == id }),
                  let request = try? store.request(for: row),
                  let media = row.thumbnailMedia(in: request) else { return }
            _ = try await VerifiedImage.load(
                media, maxPixelSize: Int((Appearance.inboxTile + 12) * 3), from: files
            )
        })
    }
}

struct InboxRowButton: ButtonStyle {
    let selected: Bool
    let focused: Bool
    @Environment(\.palette) private var palette
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let fill = selected ? palette.selection : hovering ? palette.hover : Color.clear
        configuration.label
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: Appearance.target, alignment: .leading)
            .background(configuration.isPressed ? palette.hover : fill, in: shape)
            .overlay {
                if focused || selected {
                    shape.strokeBorder(Color.meatbox.opacity(focused ? 1 : 0.65),
                                       lineWidth: focused ? 2 : 1)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(shape)
            .onHover { hovering = $0 }
            .padding(.horizontal, 12)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct InboxRowContent: View {
    let row: PendingDecisionSummary
    let request: DecisionRequest?
    let files: AttachmentStore?
    let refreshes: Int
    let summary: String?
    let showProject: Bool
    let focused: Bool
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.palette) private var palette

    private var decision: Bool {
        row.section == .toAnswer
    }

    var body: some View {
        let layout = size.isAccessibilitySize ?
            AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) :
            AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        layout {
            artwork.accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    title.fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    #if os(macOS)
                        returnGlyph
                    #endif
                }
                metadata(summary: summary).foregroundStyle(palette.metadata)
                if let summary {
                    Text(verbatim: summary)
                        .font(Appearance.effect).foregroundStyle(palette.detail)
                        .accessibilityLabel(Text(verbatim: summary))
                }
            }
            .font(Appearance.metadata)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, decision ? 10 : Appearance.historyPadding)
        .padding(.horizontal, 10)
        .accessibilityElement(children: .combine)
    }

    private var title: some View {
        Text(verbatim: row.title)
            .font(decision ? Appearance.subject : Appearance.body.weight(.medium))
            .foregroundStyle(decision ? palette.text : palette.detail)
    }

    private var receivedText: Text {
        Text(row.receivedAt.compact(in: .current, relativeTo: .now))
    }

    private var returnGlyph: some View {
        Image(systemName: "return").foregroundStyle(Color.meatbox).opacity(focused ? 1 : 0)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var artwork: some View {
        if decision, let media = row.thumbnailMedia(in: request), let files {
            RowThumbnail(media: media, files: files, side: Appearance.inboxTile,
                         height: Appearance.inboxTile + 12, fallback: row.symbolName)
                .id(media.digest).id(refreshes)
        } else if !size.isAccessibilitySize {
            if decision {
                InboxTile(symbol: row.symbolName)
            } else {
                Image(systemName: row.symbolName).font(.system(size: 15))
                    .foregroundStyle(palette.metadata).frame(width: 20)
            }
        }
    }

    private func metadata(summary: String?) -> Text {
        var tokens: [Text] = []
        switch row.cue {
        case let .cap(cap):
            let token = Text("Up to \(cap.formatted)")
            tokens.append(decision ? token.fontWeight(.semibold).foregroundStyle(palette.text) :
                token)
        case .missingEvidence: tokens.append(Text("Missing evidence"))
        case let .study(count):
            guard let summary else { break }
            let unit: InboxSummaryInput.StudyUnit = row.kind == .rank ?
                .sets(blind: false) : .items
            let text = InboxSummaryInput.studyCountText(count, unit: unit)
            let units: [InboxSummaryInput.StudyUnit] = row.kind == .rank ?
                [.sets(blind: false), .sets(blind: true)] : [.items]
            let variants = units.map { InboxSummaryInput.studyCountText(count, unit: $0) }
            let spelled = NumberFormatter.localizedString(from: NSNumber(value: count),
                                                          number: .spellOut)
            let words = summary.lowercased().split { !$0.isLetter && !$0.isNumber }
                .replacing(spelled.split { !$0.isLetter }, with: [Substring(String(count))])
            let repeated = variants.contains { words.contains($0.split(separator: " ")) }
            if !repeated {
                tokens.append(Text(verbatim: text))
            }
        case let .duration(milliseconds): tokens.append(Text(playbackTime(milliseconds)))
        case .thumbnail, nil: break
        }
        tokens += context
        return tokens.reduce(receivedText) { Text("\($0)   \($1)") }.monospacedDigit()
    }

    private var context: [Text] {
        var tokens: [Text] = []
        if showProject {
            tokens.append(Text(verbatim: row.project.name))
        }
        switch row.status {
        case .open, .reference, .received: break
        case .conflict: tokens.append(Text(row.status.rawValue).foregroundStyle(palette.problem))
        default: tokens.append(Text(row.status.rawValue))
        }
        if let draft = row.draftNotice {
            tokens.append(Text(draft.label))
        }
        if decision {
            if let expiry = row.expiresAt {
                let expires = "Expires \(expiry.date.inboxTimestamp)"
                tokens.append(Text(verbatim: expires.replacing(" ", with: "\u{00A0}")))
            }
            if row.updated {
                tokens.append(Text("Updated \(row.updatedAt.date.inboxTimestamp)"))
            }
            if row.snoozed {
                tokens.append(Text("Snoozed"))
            }
            if row.muted {
                tokens.append(Text("Muted"))
            }
        }
        return tokens
    }
}

extension PendingDecisionSummary {
    var symbolName: String {
        switch kind {
        case .choice: "list.bullet.circle"
        case .response: "text.bubble"
        case .artifact: "doc"
        case .permission: "creditcard"
        case .subset: "checklist"
        case .rank: "arrow.up.arrow.down"
        case .rate: "star"
        case .buildCheck: "hammer"
        case .unknown: "questionmark.circle"
        }
    }

    func thumbnailMedia(in request: DecisionRequest?) -> PresentMedia? {
        guard case let .thumbnail(digest) = cue, let request, !request.blinded,
              request.revision.revision == expectedRevision else { return nil }
        for item in request.evidence.attachments where item.mediaType.hasPrefix("image/") {
            if case let .present(media) = item.availability, media.digest == digest {
                return media
            }
        }
        return nil
    }
}

struct InboxTile: View {
    let symbol: String
    var side = Appearance.inboxTile
    var tint: Color?
    @Environment(\.palette) private var palette

    var body: some View {
        Image(systemName: symbol).font(.system(size: 16, weight: .medium))
            .foregroundStyle(tint ?? palette.detail)
            .frame(width: side, height: side)
            .background(palette.well, in: .rect(cornerRadius: 10, style: .continuous))
    }
}

struct RowThumbnail: View {
    let media: PresentMedia
    let files: AttachmentStore
    var side = Appearance.thumbnail
    var height: CGFloat?
    var fallback: String?
    @Environment(\.displayScale) private var scale
    @Environment(\.heavyAttachmentsReady) private var heavyAttachmentsReady
    @State private var image: VerifiedImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image.pixels, scale: scale)
                    .resizable().scaledToFit()
            } else if let fallback {
                InboxTile(symbol: fallback, side: side)
            } else {
                Color.clear
            }
        }
        .frame(width: side, height: height ?? side)
        .clipShape(.rect(cornerRadius: 8, style: .continuous))
        .overlay {
            if image != nil {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
            }
        }
        .task(id: heavyAttachmentsReady) {
            guard heavyAttachmentsReady else { return }
            if let loaded = try? await VerifiedImage.load(
                media, maxPixelSize: Int(max(height ?? side, side) * scale), from: files
            ) {
                image = loaded
            }
        }
    }
}

func playbackTime(_ milliseconds: UInt64) -> String {
    let seconds = milliseconds / 1000
    let minutes = seconds / 60
    let hours = minutes / 60
    let tail = String(format: "%02llu", seconds % 60)
    return hours == 0 ? "\(minutes):\(tail)" :
        "\(hours):" + String(format: "%02llu", minutes % 60) + ":\(tail)"
}
