import MeatboxCore
import SwiftUI

struct NotchPeekView: View {
    let surface: MacSurface
    @Environment(\.palette) private var palette

    private var workspace: MacWorkspace {
        surface.workspace
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let (rows, index) = surface.peek, let store = workspace.store {
                requestButton(rows[index], store: store)
                HStack(spacing: 8) {
                    received(rows[index])
                    pager(index: index, count: rows.count)
                }
                .frame(height: Appearance.target)
            } else {
                Button {
                    workspace.coordinator?.panel.resume()
                } label: {
                    status
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                HStack(spacing: 0) {
                    Spacer()
                    inboxButton { listGlyph.frame(width: Appearance.target) }
                }
                .frame(height: Appearance.target)
                .padding(.trailing, Self.controlOverhang)
            }
        }
        .lineLimit(1)
        .padding(.top, 12)
        .padding(.bottom, 7)
        .padding(.horizontal, Appearance.inset + surface.attachedEar)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func requestButton(_ row: PendingDecisionSummary, store: InboxStore) -> some View {
        let request = try? store.request(for: row)
        return Button {
            guard workspace.store === store, store.freshness == .live,
                  (try? store.request(for: row)) != nil
            else {
                workspace.coordinator?.openInbox()
                return
            }
            workspace.coordinator?.panel.visit(.review(row.id))
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: row.title).font(Appearance.subject).foregroundStyle(palette.text)
                if let summary = workspace.summaries.text(for: row, request: request, in: store) {
                    Text(verbatim: summary)
                        .font(Appearance.effect).foregroundStyle(palette.detail)
                        .lineLimit(3).multilineTextAlignment(.leading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func received(_ row: PendingDecisionSummary) -> some View {
        let timestamp = row.receivedAt.date.inboxTimestamp
        return Group {
            if case let .cap(cap) = row.cue {
                let limit = Text("Up to \(cap.formatted)")
                    .fontWeight(.semibold).foregroundStyle(palette.text)
                Text("\(limit) · \(timestamp)")
            } else {
                Text(verbatim: timestamp)
            }
        }
        .font(Appearance.metadata).foregroundStyle(palette.metadata).monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pager(index: Int, count: Int) -> some View {
        HStack(spacing: 2) {
            stepButton("Previous request", symbol: "chevron.left", offset: -1)
                .disabled(index == 0)
            inboxButton {
                HStack(spacing: 6) {
                    listGlyph
                    Text(verbatim: "\(count) of \(count)").hidden()
                        .overlay { Text(verbatim: "\(index + 1) of \(count)") }
                        .font(Appearance.metadata.weight(.semibold)).monospacedDigit()
                }
                .padding(.horizontal, 8)
            }
            .accessibilityValue("\(index + 1) of \(count)")
            stepButton("Next request", symbol: "chevron.right", offset: 1)
                .disabled(index + 1 >= count)
        }
        .fixedSize()
        .padding(.trailing, Self.controlOverhang)
    }

    private func stepButton(_ title: String, symbol: String, offset: Int) -> some View {
        Button { surface.stepPeek(offset) } label: {
            Image(systemName: symbol).font(Self.glyph).frame(width: Appearance.target)
        }
        .buttonStyle(PeekControlButtonStyle())
        .accessibilityLabel(title)
    }

    private func inboxButton(@ViewBuilder label: () -> some View) -> some View {
        Button { workspace.coordinator?.openInbox() } label: { label() }
            .buttonStyle(PeekControlButtonStyle())
            .help("Open Inbox")
            .accessibilityLabel("Open Inbox, \(workspace.count.description)")
    }

    private var listGlyph: some View {
        Image(systemName: "list.bullet").font(Self.glyph)
    }

    private static let glyph = Font.system(size: 11, weight: .semibold)
    private static let controlOverhang: CGFloat = -9

    private var status: some View {
        HStack(spacing: 12) {
            switch workspace.count {
            case let .stale(count):
                InboxTile(symbol: "clock", tint: palette.attention).accessibilityHidden(true)
                statusCopy(title: "\(count) to answer", detail: workspace.connection)
            case .unknownUnavailable:
                InboxTile(symbol: "questionmark.circle", tint: palette.problem)
                    .accessibilityHidden(true)
                statusCopy(title: workspace.store == nil ? "No account connected" :
                    workspace.count.description,
                    detail: workspace.store == nil ? "Open Inbox to connect an account" :
                        workspace.connection)
            case .live:
                Text("Nothing to answer")
            }
        }
        .font(Appearance.subject)
    }

    private func statusCopy(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail).font(Appearance.effect)
                .foregroundStyle(palette.detail).lineLimit(2)
        }
    }
}

private struct PeekControlButtonStyle: ButtonStyle {
    @Environment(\.palette) private var palette
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let raised = enabled && hovering
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let ink = hovering || configuration.isPressed ? palette.text : palette.detail
        configuration.label
            .foregroundStyle(enabled ? ink : palette.controlBorder.opacity(0.55))
            .frame(height: 24)
            .background(raised ? Color(sRGB: palette.tokens.raised) : .clear, in: shape)
            .overlay {
                if raised, contrast == .increased {
                    shape.strokeBorder(palette.controlBorder, lineWidth: 1)
                }
            }
            .brightness(enabled && configuration.isPressed ? -0.12 : 0)
            .frame(minWidth: Appearance.target, minHeight: Appearance.target)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}
