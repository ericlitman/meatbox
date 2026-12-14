import MeatboxCore
import SwiftUI

extension Timestamp {
    var instant: Date {
        Date(timeIntervalSince1970: Double(unixSeconds) + Double(nanoseconds) / 1_000_000_000)
    }

    var local: String {
        instant.formatted(date: .abbreviated, time: .standard)
    }
}

extension MoneyAmount {
    var display: String {
        "\(currency.stringValue) \(amount.stringValue)"
    }
}

struct MacInboxRow: View {
    let row: PendingDecisionSummary
    let expiry: Timestamp?
    private let colors: [Color] = [.blue, .teal, .green, .orange, .pink, .brown, .cyan, .red]

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(row.project.initials)
                .font(.caption.bold()).frame(width: 30, height: 30)
                .background(
                    colors[row.project.paletteIndex].opacity(0.22),
                    in: .rect(cornerRadius: 9)
                )
                .accessibilityLabel(row.project.name).help(row.project.name)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(row.kind == .buildCheck ? "Build check" : row.kind.rawValue.capitalized)
                    if row.unsynced {
                        Image(systemName: "circle.fill").font(.caption2)
                            .accessibilityLabel("Unsynced draft").help("Unsynced draft")
                    }
                    Spacer()
                    Text(
                        row.receivedAt.instant,
                        format: .relative(presentation: .named, unitsStyle: .abbreviated)
                    )
                    .monospacedDigit().help(row.receivedAt.local)
                }.font(.caption).foregroundStyle(.secondary)
                Text(row.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                if let summary = row.summary {
                    Text(summary).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                cues.font(.caption.weight(.medium))
            }
        }.lineLimit(nil).padding(.vertical, 8)
    }

    @ViewBuilder private var cues: some View {
        switch row.cue {
        case let .cap(cap): Text("Up to \(cap.display)").monospacedDigit()
        case .missingEvidence: Label("Missing evidence", systemImage: "exclamationmark.triangle")
        case let .study(count): Text("\(count) \(row.kind == .rank ? "sets" : "items")")
        case let .duration(milliseconds): Text("\(milliseconds) ms").monospacedDigit()
        default: EmptyView()
        }
        if let waiting = row.waiting {
            Text(waiting.rawValue).padding(.horizontal, 7).padding(.vertical, 3)
                .background(.quaternary, in: Capsule())
        }
        if let expiry, row.group == .open {
            Label("Expires \(expiry.local)", systemImage: "clock").monospacedDigit()
        }
    }
}
