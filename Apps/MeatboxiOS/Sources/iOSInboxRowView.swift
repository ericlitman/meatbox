import MeatboxCore
import SwiftUI

struct IOSInboxRowView: View {
    let row: PendingDecisionSummary
    let expiry: Timestamp?
    let open: () -> Void
    @Environment(\.dynamicTypeSize) private var size
    @State private var showProject = false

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
        case .thumbnail: Label("Image", systemImage: "photo")
        case .waiting, nil: EmptyView()
        }
        if let expiry, row.group == .open {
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
