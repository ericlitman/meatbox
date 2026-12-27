import MeatboxCore
import SwiftUI

struct NotchContent: View {
    static let splitWidth: CGFloat = 1000
    private static let sidebarWidth: CGFloat = 300
    private static let shortcutWidth: CGFloat = 480
    private static let positionWidth: CGFloat = 440
    private static let tightWidth: CGFloat = 380
    @Bindable var surface: MacSurface
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var width: CGFloat = 0
    @FocusState private var focused: Bool
    private var workspace: MacWorkspace {
        surface.workspace
    }

    private var controller: NotchPanelController? {
        workspace.coordinator?.panel
    }

    private var split: Bool {
        surface.detached && width >= Self.splitWidth
    }

    private var showsSidebar: Bool {
        split && surface.sidebar && surface.page.isReview && workspace.store != nil
    }

    private var choosingSetupServer: Bool {
        workspace.setup.step == .launch
            || workspace.setup.step == .otherHost
            || workspace.setup.step == .deviceApproval
    }

    private var browsingBonjour: Bool {
        ServerDiscovery.shouldBrowseBonjour(
            body: surface.body, choosingSetupServer: choosingSetupServer, preview: workspace.preview
        )
    }

    var body: some View {
        let mode: DesignTokens.Surface = surface
            .detached ? (scheme == .dark ? .dark : .light) : .attached
        let palette = ReaderPalette(tokens: DesignTokens(
            mode,
            increasedContrast: contrast == .increased
        ))
        VStack(spacing: 0) {
            if surface.visiting, surface.page != .setup {
                chrome.focused($focused)
                if surface.selection == nil {
                    MacBanners(surface: surface)
                        .padding(.horizontal, surface.attachedEar)
                }
            }
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onChange(of: focused) { surface.focused = focused }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .background(Color(sRGB: palette.tokens.background))
        .font(Appearance.body)
        .foregroundStyle(palette.text)
        .environment(\.palette, palette)
        .environment(\.heavyAttachmentsReady, surface.detached || surface.heavyAttachmentsReady)
        .environment(\.colorScheme, surface.detached ? scheme : .dark)
        .tint(.meatbox)
        .task(id: workspace.count) {
            if let store = workspace.store {
                await workspace.notifications?.reconcile(store.cache, freshness: store.freshness)
            }
        }
        .task(id: browsingBonjour) {
            guard browsingBonjour else { return }
            await workspace.browse(body: surface.body, choosingSetupServer: choosingSetupServer)
        }
    }

    @ViewBuilder private var content: some View {
        switch surface.page {
        case .collapsed: EmptyView()
        case .peek: NotchPeekView(surface: surface)
        case .setup:
            SetupView(surface: surface, session: workspace.setup, handle: dragHandle)
                .padding(.horizontal, surface.attachedEar)
        case .pairing:
            ScrollView { MacPairingView(workspace: workspace, surface: surface) }
                .padding(.horizontal, surface.attachedEar)
        case .inbox where workspace.store == nil:
            ScrollView {
                if !workspace.preview || SetupFixtures.enabled {
                    ContentUnavailableView {
                        Label("Inbox", systemImage: "tray")
                    } actions: {
                        Button("Continue setup") { controller?.visit(.setup) }
                            .buttonStyle(ReaderButton(primary: true))
                            .keyboardShortcut(.defaultAction)
                    }
                }
                ForEach(workspace.unsupported.indices, id: \.self) { index in
                    UnsupportedRow(envelope: workspace.unsupported[index])
                }
            }
        case .inbox, .review:
            ZStack(alignment: .topLeading) {
                if surface.detached || surface.page == .inbox, let store = workspace.store {
                    queue(store)
                }
                if surface.page.isReview {
                    HStack(spacing: 0) {
                        if showsSidebar {
                            Divider().padding(.leading, Self.sidebarWidth)
                        }
                        MacReaderDestination(surface: surface).focused($focused)
                            .id(surface.selection)
                            .padding(.horizontal, surface.attachedEar)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func queue(_ store: InboxStore) -> some View {
        let place: MacQueueView.Place = surface.page == .inbox ? .page :
            showsSidebar ? .sidebar : .hidden
        let confirmation = store.freshness == .live ? workspace.confirmation : nil
        return VStack(spacing: 0) {
            if surface.page == .inbox, let confirmation {
                Label(confirmation, systemImage: "checkmark.circle")
            }
            MacQueueView(store: store, surface: surface, place: place)
                .simultaneousGesture(TapGesture().onEnded { workspace.confirmation = nil })
        }
        .frame(width: showsSidebar ? Self.sidebarWidth : nil)
        .focused($focused)
        .opacity(place == .hidden ? 0 : 1)
        .disabled(place == .hidden)
        .allowsHitTesting(place != .hidden)
        .accessibilityHidden(place == .hidden)
    }

    private var glyphOverhang: CGFloat {
        let glyphWidth: CGFloat = 12
        return -(Appearance.target - glyphWidth) / 2
    }

    private var chrome: some View {
        HStack(spacing: 0) {
            if !surface.detached, surface.page == .inbox {
                Text(MeatboxRuntime.appName).font(Appearance.inbox)
                    .foregroundStyle(ReaderPalette.attached.text)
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
                    Button { workspace.coordinator?.settings() } label: {
                        icon("Settings", "gearshape")
                    }.help("Settings")
                    Button { controller?.dismiss() } label: {
                        icon("Close", "xmark")
                    }.help("Close")
                }
                .padding(.trailing, glyphOverhang)
                .frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                navigation
            }
        }
        .controlSize(.large)
        .buttonStyle(.borderless)
        .foregroundStyle(surface.detached ? Appearance.detail : ReaderPalette.attached.detail)
        .padding(.horizontal, Appearance.inset + surface.attachedEar)
        .frame(height: 44)
    }

    private func icon(_ title: String, _ symbol: String) -> some View {
        Label(title, systemImage: symbol).labelStyle(.iconOnly)
            .frame(width: Appearance.target, height: Appearance.target)
            .contentShape(Rectangle())
    }

    private var navigation: some View {
        HStack(spacing: surface.detached && width < Self.tightWidth ? 4 : 8) {
            if surface.detached {
                if surface.page == .inbox, workspace.store != nil, workspace.setup.inProgress {
                    Button("Continue setup") { controller?.visit(.setup) }
                } else if split, case .review = surface.page {
                    Button("Show Inbox", systemImage: "sidebar.left") { surface.sidebar.toggle() }
                        .labelStyle(.iconOnly)
                } else if surface.page != .inbox, workspace.store != nil {
                    Button("Inbox", systemImage: "chevron.left") { controller?.back() }
                    if surface.selection != nil, width >= Self.shortcutWidth {
                        ShortcutHint(shortcut: workspace.shortcut)
                    }
                }
                Spacer(minLength: 0)
                CardPager(surface: surface, showsPosition: width >= Self.positionWidth)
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
                    if surface.selection != nil {
                        ShortcutHint(shortcut: workspace.shortcut)
                    }
                    Spacer()
                }
                CardPager(surface: surface)
                if surface.selection != nil {
                    Button("Detach", systemImage: "macwindow.on.rectangle") {
                        controller?.detach()
                    }.labelStyle(.iconOnly).frame(minWidth: 28, minHeight: 28).help("Detach")
                }
                if let id = surface.selection, let request = workspace.store?.cache.requests[id] {
                    MacRequestMenu(surface: surface, request: request)
                }
                Button("Close", systemImage: "xmark") { controller?.dismiss() }
                    .labelStyle(.iconOnly)
                    .frame(minWidth: Appearance.target, minHeight: Appearance.target)
                    .padding(.trailing, glyphOverhang).help("Close")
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
        if workspace.t3Integration.server == .reconnect {
            HStack {
                Label("Reconnect T3 Code on \(workspace.serverName)",
                      systemImage: "exclamationmark.triangle")
                Spacer()
                Button("Settings") { workspace.coordinator?.settings() }
            }.padding(12)
        }
    }
}
