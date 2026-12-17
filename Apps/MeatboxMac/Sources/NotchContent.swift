import MeatboxCore
import SwiftUI

struct NotchContent: View {
    static let splitWidth: CGFloat = 1000
    @Bindable var surface: MacSurface
    @Environment(\.colorScheme) private var scheme
    @State private var width: CGFloat = 0
    private var workspace: MacWorkspace {
        surface.workspace
    }

    private var controller: NotchPanelController? {
        workspace.coordinator?.panel
    }

    private var split: Bool {
        surface.detached && width >= Self.splitWidth
    }

    var body: some View {
        VStack(spacing: 0) {
            if surface.visiting {
                chrome
                if surface.selection == nil {
                    MacBanners(surface: surface)
                }
            }
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .scrollIndicators(surface.detached ? .automatic : .hidden)
        .background(surface.detached ? Color(nsColor: .windowBackgroundColor) : .black)
        .font(Appearance.body)
        .foregroundStyle(surface.detached ? Color.primary : ReaderPalette.attached.text)
        .environment(\.palette, surface.detached ? ReaderPalette() : .attached)
        .environment(\.colorScheme, surface.detached ? scheme : .dark)
        .tint(.meatbox)
        .task(id: workspace.count) {
            workspace.coordinator?.updateAttention()
            if let store = workspace.store {
                await workspace.notifications?.reconcile(store.cache, freshness: store.freshness)
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch surface.page {
        case .collapsed: EmptyView()
        case .peek: peek
        case .pairing:
            ScrollView { MacPairingView(workspace: workspace, surface: surface) }
        case .inbox:
            if let store = workspace.store {
                if let confirmation = workspace.confirmation, store.freshness == .live {
                    Label(confirmation, systemImage: "checkmark.circle")
                }
                if workspace.notifications?.needsFirstVisit == true {
                    Text("Decision notifications are on for this inbox.")
                }
                MacQueueView(store: store, surface: surface)
                    .simultaneousGesture(TapGesture().onEnded { workspace.confirmation = nil })

            } else {
                ScrollView {
                    ForEach(workspace.unsupported.indices, id: \.self) { index in
                        UnsupportedRow(envelope: workspace.unsupported[index])
                    }
                }
            }
        case .review:
            HStack(spacing: 0) {
                if split, surface.sidebar, let store = workspace.store {
                    MacQueueView(store: store, surface: surface).frame(width: 300)
                    Divider()
                }
                MacReaderDestination(surface: surface).id(surface.selection)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var chrome: some View {
        HStack(spacing: 0) {
            if !surface.detached, surface.page == .inbox {
                Text("Inbox").font(Appearance.inbox).foregroundStyle(ReaderPalette.attached.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                dragHandle
                HStack(spacing: 6) {
                    let searchActive = surface.searching ||
                        workspace.store?.filter.search.isEmpty == false
                    Button { surface.searching = true } label: {
                        icon("Search", "magnifyingglass")
                    }
                    .foregroundStyle(searchActive ? Color.meatbox : ReaderPalette.attached.detail)
                    .help("Search (⌘F)").disabled(workspace.store == nil)
                    if let store = workspace.store {
                        InboxMenus(store: store)
                    }
                    Menu {
                        Button("Refresh", systemImage: "arrow.clockwise") {
                            Task { await workspace.refreshManually() }
                        }
                        Button("Settings", systemImage: "gearshape") {
                            workspace.coordinator?.settings()
                        }
                    } label: {
                        icon("More", "ellipsis.circle")
                    }
                    .tint(ReaderPalette.attached.detail)
                    .menuStyle(.borderlessButton).menuIndicator(.hidden)
                    .frame(width: Appearance.target, height: Appearance.target).help("More")
                    Button { controller?.dismiss() } label: {
                        icon("Close", "xmark")
                    }.help("Close")
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                navigation
            }
        }
        .controlSize(.large)
        .buttonStyle(.borderless)
        .foregroundStyle(surface.detached ? Appearance.detail : ReaderPalette.attached.detail)
        .padding(.horizontal, Appearance.inset)
        .frame(height: 44)
    }

    private func icon(_ title: String, _ symbol: String) -> some View {
        Label(title, systemImage: symbol).labelStyle(.iconOnly)
            .frame(width: Appearance.target, height: Appearance.target)
            .contentShape(Rectangle())
    }

    private var navigation: some View {
        HStack(spacing: 8) {
            if surface.detached {
                if split, case .review = surface.page {
                    Button("Show Inbox", systemImage: "sidebar.left") { surface.sidebar.toggle() }
                        .labelStyle(.iconOnly)
                } else if surface.page != .inbox, workspace.store != nil {
                    Button("Inbox", systemImage: "chevron.left") {
                        if surface.save() {
                            surface.navigate(.inbox)
                        }
                    }
                }
                Spacer()
                if let id = surface.selection, let request = workspace.store?.cache.requests[id] {
                    MacRequestMenu(surface: surface, request: request)
                }
                Toggle("Stay on Top", isOn: $surface.pinned)
                    .onChange(of: surface.pinned) { _, pinned in controller?.pin(pinned) }
                Button("Reattach") { controller?.reattach() }
            } else {
                if surface.page == .pairing {
                    if workspace.current != nil, !workspace.joining {
                        Button("Cancel") { workspace.coordinator?.openInbox() }
                    }
                    Spacer()
                } else {
                    Button("Inbox", systemImage: "chevron.left") { controller?.back() }
                    Spacer()
                }
                if surface.selection != nil {
                    Button("Detach", systemImage: "macwindow.on.rectangle") {
                        controller?.detach()
                    }.labelStyle(.iconOnly).frame(minWidth: 28, minHeight: 28).help("Detach")
                }
                if let id = surface.selection, let request = workspace.store?.cache.requests[id] {
                    MacRequestMenu(surface: surface, request: request)
                }
                Button("Close", systemImage: "xmark") { controller?.dismiss() }
                    .labelStyle(.iconOnly).frame(minWidth: 28, minHeight: 28).help("Close")
            }
        }
        .overlay {
            if !surface.detached, surface.selection != nil {
                dragHandle
            }
        }
    }

    private var dragHandle: some View {
        Capsule().fill(.secondary).frame(width: 32, height: 4)
            .frame(width: 44, height: 44).contentShape(Rectangle())
            .gesture(DragGesture().onChanged { value in
                controller?.drag(value.translation.height)
            }.onEnded { value in
                controller?.finishDrag(value.translation.height)
            })
            .help("Drag down to detach")
            .accessibilityHidden(true)
    }

    private var peek: some View {
        let row = workspace.store?.freshness == .live ? surface.eligible.first : nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(workspace.count.description).foregroundStyle(.secondary)
                Spacer()
                Button("Open Inbox") { workspace.coordinator?.openInbox() }
            }
            if let row {
                Button {
                    guard (try? workspace.store?.request(for: row)) != nil else {
                        workspace.coordinator?.openInbox()
                        return
                    }
                    controller?.visit(.review(row.id))
                } label: {
                    Text(row.title).font(Appearance.inbox).lineLimit(2)
                        .multilineTextAlignment(.leading)
                }.buttonStyle(.plain)
            } else {
                Text(workspace.count == .live(0) ? "Nothing to answer" : workspace.connection)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
        .onTapGesture { controller?.resume() }
    }
}

struct MacBanners: View {
    let surface: MacSurface

    var body: some View {
        let workspace = surface.workspace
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
}
