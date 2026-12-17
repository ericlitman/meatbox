import MeatboxCore
import SwiftUI

struct NotchPeekView: View {
    let surface: MacSurface
    @Environment(\.palette) private var palette

    private var workspace: MacWorkspace {
        surface.workspace
    }

    var body: some View {
        HStack(spacing: 12) {
            if let row = surface.peekRow, let store = workspace.store {
                requestButton(row, store: store)
                inboxButton("Inbox \(workspace.count.badge)")
            } else {
                status
                inboxButton("Inbox")
            }
        }
        .buttonStyle(.plain)
        .lineLimit(1)
        .padding(.horizontal, Appearance.inset + surface.attachedEar)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func inboxButton(_ title: String) -> some View {
        Button {
            workspace.coordinator?.openInbox()
        } label: {
            HStack(spacing: 4) {
                Text(verbatim: title)
                Image(systemName: "chevron.right").imageScale(.small)
            }
            .font(Appearance.action).foregroundStyle(Color.meatbox)
            .frame(minHeight: 36).contentShape(Rectangle())
        }
        .fixedSize()
        .accessibilityLabel("Open Inbox, \(workspace.count.description)")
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
            HStack(spacing: 12) {
                artwork(row, request: request).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: row.title).font(Appearance.subject)
                    if let summary = workspace.summaries.text(
                        for: row,
                        request: request,
                        in: store
                    ) {
                        Text(verbatim: summary)
                            .font(Appearance.effect).foregroundStyle(palette.detail)
                            .lineLimit(2)
                    }
                    if case let .cap(cap) = row.cue {
                        Text("Up to \(cap.formatted)").font(Appearance.metadata.weight(.semibold))
                    }
                }
                .foregroundStyle(palette.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
    }

    private var status: some View {
        HStack(spacing: 10) {
            switch workspace.count {
            case .stale:
                Image(systemName: "clock").foregroundStyle(palette.attention)
                connectionStatus
            case .unknownUnavailable:
                Image(systemName: "questionmark.circle").foregroundStyle(palette.problem)
                connectionStatus
            case .live:
                Text("Nothing to answer")
            }
        }
        .font(Appearance.subject)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var connectionStatus: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(workspace.count.description)
            Text(workspace.connection).font(Appearance.effect)
                .foregroundStyle(palette.detail).lineLimit(1)
        }
    }

    @ViewBuilder private func artwork(
        _ row: PendingDecisionSummary, request: DecisionRequest?
    ) -> some View {
        if let media = row.thumbnailMedia(in: request), let files = workspace.media {
            RowThumbnail(media: media, files: files, side: Appearance.inboxTile,
                         height: Appearance.inboxTile + 12, fallback: row.symbolName)
                .id(media.digest).id(workspace.manualRefreshes)
        } else {
            InboxTile(symbol: row.symbolName)
        }
    }
}
