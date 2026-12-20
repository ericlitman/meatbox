import MeatboxCore
import SwiftUI

struct IOSInboxRowView: View {
    let row: PendingDecisionSummary
    let request: DecisionRequest?
    let files: AttachmentStore?
    let refreshes: Int
    let summary: String?
    let showProject: Bool
    let selected: Bool
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            InboxRowContent(row: row, request: request, files: files, refreshes: refreshes,
                            summary: summary, showProject: showProject, focused: false)
        }
        .buttonStyle(InboxRowButton(selected: selected, focused: false))
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
    }
}

struct SampleInboxRow: View {
    let connect: () -> Void
    let labelFocused: AccessibilityFocusState<Bool>.Binding
    @Environment(\.palette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(spacing: 0) {
            if dynamicTypeSize.isAccessibilitySize {
                stacked
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    modeLabel
                    Spacer(minLength: 8)
                    connectButton
                }
            }
            ReaderDivider()
        }
    }

    private var modeLabel: some View {
        HStack(spacing: 8) {
            Image(systemName: "tray")
                .accessibilityHidden(true)
            Text("Sample inbox")
        }
        .font(Appearance.section)
        .foregroundStyle(palette.detail)
        .accessibilityElement(children: .combine)
        .accessibilityFocused(labelFocused)
    }

    private var connectButton: some View {
        Button("Connect a server", action: connect)
            .buttonStyle(ReaderButton(link: true))
            .accessibilityHint("Returns to pairing and clears sample answers.")
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 4) {
            modeLabel
                .fixedSize(horizontal: false, vertical: true)
            connectButton
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 8)
    }
}

struct SampleCentered: ViewModifier {
    let active: Bool
    let width: CGFloat
    var horizontalPadding: CGFloat = 0

    func body(content: Content) -> some View {
        if active {
            content
                .padding(.horizontal, horizontalPadding)
                .frame(maxWidth: width, alignment: .leading)
                .frame(maxWidth: .infinity)
                .listRowInsets(EdgeInsets())
        } else {
            content
        }
    }
}

extension IOSInboxView {
    var centersSample: Bool {
        app.interactiveDemo && horizontalSizeClass == .regular
    }

    var sampleRowWidth: CGFloat {
        Appearance.measure + 2 * Appearance.rowInset
    }

    var sampleInsetWidth: CGFloat {
        Appearance.measure + 2 * Appearance.inset
    }

    @ViewBuilder var sampleTopInset: some View {
        let showsFilter = (!buffer.rows.isEmpty || !unsupported.isEmpty)
            && store.filter.scopeLabel(projects: store.inboxProjects) != nil
        if showsFilter || showsSyncBanner {
            VStack(spacing: 0) {
                if showsFilter {
                    InboxFilterBar(store: store)
                        .padding(.horizontal, Appearance.inset)
                        .frame(maxWidth: centersSample ? sampleInsetWidth : nil)
                }
                if showsSyncBanner {
                    SyncBanner(store: store) { Task { await app.refresh() } } repair: {
                        app.repair()
                    }
                    .padding(.horizontal, Appearance.inset).padding(.vertical, 8)
                    .frame(maxWidth: centersSample ? sampleInsetWidth : nil)
                }
            }
            .frame(maxWidth: centersSample ? .infinity : nil)
            .background(.bar)
        }
    }

    @ViewBuilder var sampleListRow: some View {
        if app.interactiveDemo, app.path.isEmpty {
            SampleInboxRow(connect: app.leaveSampleInbox, labelFocused: $sampleLabelFocused)
                .padding(.horizontal, Appearance.rowInset)
                .frame(maxWidth: centersSample ? sampleRowWidth : .infinity)
                .frame(maxWidth: .infinity)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
        }
    }

    var pinnedChecks: [DecisionRequest] {
        guard !app.interactiveDemo else { return [] }
        return store.cache.requests.values.filter { request in
            guard case .buildCheck = request.interaction else { return false }
            return DeviceCheckActivityController.pinned(request)
        }
        .sorted { $0.identity.requestId.stringValue < $1.identity.requestId.stringValue }
    }
}
