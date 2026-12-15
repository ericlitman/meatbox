import MeatboxCore
import SwiftUI

struct MacInboxSplitView: View {
    @Bindable var surface: MacSurface
    @Environment(\.colorScheme) private var scheme
    private var workspace: MacWorkspace {
        surface.workspace
    }

    private var controller: NotchPanelController? {
        workspace.coordinator?.panel
    }

    var body: some View {
        VStack(spacing: 0) {
            if surface.visiting {
                chrome
                if let message = workspace.message {
                    HStack {
                        Label(message, systemImage: "exclamationmark.triangle")
                        Spacer()
                        Button("Dismiss") { workspace.message = nil }
                    }.padding(12)
                }
                if surface.retrySave {
                    HStack {
                        Text("Couldn’t save progress.")
                        Button("Retry") { _ = surface.save() }
                    }.padding(12)
                }
            }
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(surface.detached ? Color(nsColor: .windowBackgroundColor) : .black)
        .environment(\.colorScheme, surface.detached ? scheme : .dark)
        .tint(.meatbox)
    }

    @ViewBuilder private var content: some View {
        switch surface.page {
        case .collapsed: EmptyView()
        case let .peek(row, alert): peek(row, alert: alert)
        case .settings: MacSettingsView(workspace: workspace)
        case .pairing:
            ScrollView {
                PairingView(workspace: workspace, surface: surface)
                ConnectionView(workspace: workspace)
            }
        case .inbox:
            if let store = workspace.store {
                MacQueueView(store: store, surface: surface)
                ConnectionStatus(workspace: workspace).padding(12)
            } else {
                ScrollView {
                    ForEach(workspace.unsupported.indices, id: \.self) { index in
                        UnsupportedRow(envelope: workspace.unsupported[index])
                    }
                }
            }
        case .review:
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    let show = surface.detached && surface.sidebar && geometry.size.width >= 1000
                    if show, let store = workspace.store {
                        MacQueueView(store: store, surface: surface).frame(width: 300)
                        Divider()
                    }
                    MacReaderDestination(surface: surface)
                }
            }
        }
    }

    private var chrome: some View {
        HStack(spacing: 8) {
            if surface.detached {
                Button("Show Inbox", systemImage: "sidebar.left") { surface.sidebar.toggle() }
                    .labelStyle(.iconOnly)
                Spacer()
                Toggle("Stay on Top", isOn: $surface.pinned)
                    .onChange(of: surface.pinned) { _, pinned in controller?.pin(pinned) }
                Button("Reattach") { controller?.reattach() }
            } else {
                if surface.page == .inbox || surface.page == .pairing {
                    Text(surface.page == .inbox ? "Inbox" : "Meatbox").font(.headline)
                } else {
                    Button("Inbox", systemImage: "chevron.left") { controller?.back() }
                }
                Spacer()
                if surface.selection != nil {
                    Button("Detach", systemImage: "macwindow.on.rectangle") {
                        controller?.detach()
                    }.labelStyle(.iconOnly).frame(minWidth: 28, minHeight: 28).help("Detach")
                }
                if surface.page != .settings {
                    Button("Settings", systemImage: "gearshape") {
                        workspace.coordinator?.settings()
                    }
                    .labelStyle(.iconOnly).frame(minWidth: 28, minHeight: 28).help("Settings")
                }
                Button("Close", systemImage: "xmark") { controller?.dismiss() }
                    .labelStyle(.iconOnly).frame(minWidth: 28, minHeight: 28).help("Close")
            }
        }
        .controlSize(.large)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .frame(height: 44)
        .overlay {
            if !surface.detached {
                Capsule().fill(.secondary).frame(width: 32, height: 4)
                    .frame(width: 44, height: 32).contentShape(Rectangle())
                    .gesture(DragGesture().onChanged { value in
                        controller?.drag(value.translation.height)
                    }.onEnded { value in
                        controller?.finishDrag(value.translation.height)
                    })
                    .help("Drag down to detach a review")
                    .accessibilityHidden(true)
            }
        }
    }

    private func peek(_ row: PendingDecisionSummary?, alert: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(workspace.count.description).foregroundStyle(.secondary)
                Spacer()
                Button("Open Inbox") { workspace.coordinator?.openInbox() }
            }
            if let alert {
                Text(alert).font(.headline)
            } else if let row {
                Button {
                    guard (try? workspace.store?.request(for: row)) != nil else {
                        workspace.coordinator?.openInbox()
                        return
                    }
                    controller?.visit(.review(row.id))
                } label: {
                    Text(row.title).font(.headline).lineLimit(2).multilineTextAlignment(.leading)
                }.buttonStyle(.plain)
            } else {
                Text(workspace.count == .live(0) ? "Nothing to answer" : workspace.connection)
            }
        }.padding(.horizontal, 16).padding(.vertical, 12)
    }
}
