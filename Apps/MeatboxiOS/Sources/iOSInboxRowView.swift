import MeatboxCore
import SwiftUI

struct IOSInboxRowView: View {
    let row: PendingDecisionSummary
    let request: DecisionRequest?
    let files: AttachmentStore?
    let refreshes: Int
    let open: () -> Void
    @Environment(\.dynamicTypeSize) private var size
    @State private var showProject = false
    @State private var image: UIImage?
    @State private var imageDigest: ContentDigest?

    var body: some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) :
            AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        layout {
            Button { showProject = true } label: {
                ProjectBadge(mark: row.project)
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showProject) {
                Text(row.project.name).padding().presentationCompactAdaptation(.popover)
            }
            Button(action: open) {
                VStack(alignment: .leading, spacing: 5) {
                    let metadata = size.isAccessibilitySize ?
                        AnyLayout(VStackLayout(alignment: .leading)) :
                        AnyLayout(HStackLayout(alignment: .firstTextBaseline))
                    metadata {
                        Label(kind.label, systemImage: kind.icon)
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
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
        }
        .padding(.vertical, 8)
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
        let date = row.receivedAt.instant
        let formatter = DateFormatter()
        formatter.doesRelativeDateFormatting = true
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return Text(formatter.string(from: date))
            .monospacedDigit()
            .accessibilityValue(Text(date, style: .relative))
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
        case .waiting, nil: EmptyView()
        }
        if let expiry = request?.revision.expiresAt, row.group == .open {
            Label {
                Text("Expires in \(expiry.instant, style: .relative)")
            } icon: { Image(systemName: "clock") }
        }
        if let waiting = row.waiting {
            Label(waiting.rawValue, systemImage: "hourglass")
        }
        if row.unsynced {
            Label("Draft on iPhone", systemImage: "circle.fill").foregroundStyle(.tint)
        }
    }

    private var kind: (label: String, icon: String) {
        switch row.kind {
        case .choice: ("Choose", "checkmark.circle")
        case .response: ("Reply", "text.bubble")
        case .artifact: ("Reference", "doc.text")
        case .permission: ("Permission", "lock")
        case .subset: ("Recheck", "checklist")
        case .rank: ("Rank", "list.number")
        case .rate: ("Rate", "star")
        case .buildCheck: ("Build check", "iphone")
        case .unknown: ("Unsupported", "questionmark.circle")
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
