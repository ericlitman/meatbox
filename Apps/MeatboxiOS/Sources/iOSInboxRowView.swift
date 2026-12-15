import MeatboxCore
import SwiftUI

struct IOSInboxRowView: View {
    let row: PendingDecisionSummary
    let request: DecisionRequest?
    let files: AttachmentStore?
    let refreshes: Int
    let open: () -> Void
    @Environment(\.dynamicTypeSize) private var size
    @State private var image: UIImage?
    @State private var imageDigest: ContentDigest?

    var body: some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) :
            AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        Button(action: open) {
            layout {
                ProjectBadge(mark: row.project).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    let metadata = size.isAccessibilitySize ?
                        AnyLayout(VStackLayout(alignment: .leading)) :
                        AnyLayout(HStackLayout(alignment: .firstTextBaseline))
                    metadata {
                        Text(row.project.name)
                        if !size.isAccessibilitySize {
                            Spacer(minLength: 0)
                        }
                        received
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    Text(row.title).font(.headline)
                    if let summary = row.summary {
                        Text(summary).font(.subheadline).foregroundStyle(.secondary)
                    }
                    indicators.font(.footnote.weight(.semibold)).monospacedDigit()
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets())
        .accessibilityElement(children: .combine)
        .task(id: [thumbnail?.id.stringValue, media?.digest.stringValue, String(refreshes)]) {
            await loadThumbnail()
        }
        .onDisappear { image = nil }
    }

    private var thumbnail: Attachment? {
        guard case let .thumbnail(digest) = row.cue else { return nil }
        return request?.evidence.attachments.first { attachment in
            guard case let .present(media) = attachment.availability else { return false }
            return attachment.mediaType.hasPrefix("image/") && media.digest == digest
        }
    }

    private var media: PresentMedia? {
        guard case let .present(media)? = thumbnail?.availability else { return nil }
        return media
    }

    private func loadThumbnail() async {
        let digest = media?.digest
        if imageDigest != digest {
            image = nil
            imageDigest = nil
        }
        guard image == nil, let files, let media,
              let file = try? await files.file(for: media),
              let decoded = await IOSAttachmentView.thumbnail(file, edge: 128),
              !Task.isCancelled
        else { return }
        image = UIImage(cgImage: decoded)
        imageDigest = digest
    }

    private var received: some View {
        Text(row.receivedAt.instant.formatted()).monospacedDigit()
    }

    @ViewBuilder private var indicators: some View {
        switch row.cue {
        case let .cap(amount): Text("Up to \(amount.display)")
        case .missingEvidence: Label("Missing evidence", systemImage: "exclamationmark.triangle")
        case let .study(count): Text(row.kind == .rank ? "\(count) sets" : "\(count) items")
        case let .duration(milliseconds): Text("\(milliseconds) ms")
        case .thumbnail:
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityLabel(thumbnail?.accessibleDescription ?? "Image")
            } else {
                Image(systemName: "photo")
                    .frame(width: 64, height: 64)
                    .background(.fill.secondary)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityLabel(thumbnail?.accessibleDescription ?? "Image")
            }
        case nil: EmptyView()
        }
        if let expiry = request?.revision.expiresAt, row.section == .toAnswer {
            Label {
                Text("Expires in \(expiry.instant, style: .relative)")
            } icon: { Image(systemName: "clock") }
        }
        RowStatus(row: row)
        if row.unsynced {
            Label("Draft on iPhone", systemImage: "circle.fill").foregroundStyle(.tint)
        }
    }
}

struct ProjectBadge: View {
    let mark: ProjectMark

    var body: some View {
        let colors: [Color] = [.blue, .teal, .green, .orange, .red, .pink, .brown, .cyan]
        Text(mark.initials)
            .font(.subheadline.bold())
            .padding(4)
            .frame(minWidth: 44, minHeight: 44)
            .background(colors[mark.paletteIndex].opacity(0.19),
                        in: RoundedRectangle(cornerRadius: 12))
            .accessibilityLabel(mark.name)
    }
}
