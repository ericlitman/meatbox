import MeatboxCore
import SwiftUI

struct InboxRowContent: View {
    let row: PendingDecisionSummary
    let request: DecisionRequest?
    let files: AttachmentStore?
    let refreshes: Int
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.palette) private var palette

    var body: some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(
            alignment: .leading,
            spacing: 8
        ))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        layout {
            ProjectBadge(mark: row.project).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(row.project.name).fixedSize()
                        Spacer(minLength: 8)
                        received.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.project.name)
                        received
                    }
                }
                .foregroundStyle(palette.metadata)
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.title).font(Appearance.subject)
                        if let summary = row.summary {
                            Text(summary).font(Appearance.effect).foregroundStyle(palette.detail)
                        }
                        indicators
                        RowStatus(row: row).padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if let media, let files {
                        RowThumbnail(media: media, files: files)
                            .id(media.digest).id(refreshes)
                    }
                }.padding(.top, 2)
            }
            .font(Appearance.metadata)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .readerTypography(scheme)
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 14)
        .padding(.horizontal, Appearance.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var received: some View {
        Text(InboxDate.row.string(row.receivedAt.date))
            .monospacedDigit()
    }

    private var media: PresentMedia? {
        guard case let .thumbnail(digest) = row.cue, let request, !request.blinded,
              request.revision.revision == row.expectedRevision else { return nil }
        for item in request.evidence.attachments where item.mediaType.hasPrefix("image/") {
            if case let .present(media) = item.availability, media.digest == digest {
                return media
            }
        }
        return nil
    }

    @ViewBuilder private var indicators: some View {
        switch row.cue {
        case let .cap(cap): Text("Up to \(cap.formatted)").monospacedDigit()
        case .missingEvidence: Label("Missing evidence", systemImage: "exclamationmark.triangle")
        case let .study(count): Text("\(count) \(row.kind == .rank ? "sets" : "items")")
            .monospacedDigit()
        case let .duration(milliseconds): Text(playbackTime(milliseconds)).monospacedDigit()
        default: EmptyView()
        }
        if let expiry = row.expiresAt, row.section == .toAnswer {
            Label("Expires \(expiry.date.inboxTimestamp)", systemImage: "clock").monospacedDigit()
        }
        if row.unsynced {
            Label("Draft on this device", systemImage: "icloud.slash")
        }
    }
}

struct RowThumbnail: View {
    let media: PresentMedia
    let files: AttachmentStore
    var side = Appearance.thumbnail
    var height: CGFloat?
    @Environment(\.displayScale) private var scale
    @State private var image: VerifiedImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image.pixels, scale: scale)
                    .resizable().scaledToFit()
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
        .task {
            image = try? await VerifiedImage.load(media,
                                                  maxPixelSize: Int(max(height ?? side, side) *
                                                      scale),
                                                  from: files)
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
