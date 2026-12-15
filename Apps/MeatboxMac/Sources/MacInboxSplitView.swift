import MeatboxCore
import SwiftUI

struct MacQueueView: View {
    @Bindable var store: InboxStore
    let surface: MacSurface
    @State private var buffer = HitTargetStabilityBuffer()
    @State private var hovering = false
    @State private var scrolling = false
    @State private var moving = false
    @FocusState private var searching: Bool
    @FocusState private var navigating: Bool
    @Environment(\.palette) private var palette

    private var held: Bool {
        hovering || scrolling || moving
    }

    private var rows: [PendingDecisionSummary] {
        store.projection.rows
    }

    private var unsupported: [UnsupportedEnvelope] {
        (surface.workspace.unsupported
            + store.cache.unsupported.sorted { $0.key < $1.key }.map(\.value))
            .filter(store.filter.includes)
    }

    var body: some View {
        VStack(spacing: 0) {
            filters
            ScrollViewReader { proxy in
                List {
                    ForEach(InboxSection.allCases, id: \.self) { section in
                        let items = buffer.rows.filter { $0.section == section }
                        if !items.isEmpty || (section == .reference && !unsupported.isEmpty) {
                            Group {
                                Text(section.heading(items)).font(Appearance.metadata)
                                    .foregroundStyle(palette.metadata)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, Appearance.inset)
                                    .padding(.top, 20).padding(.bottom, 8)
                                    .accessibilityAddTraits(.isHeader)
                                    .listRowInsets(EdgeInsets()).listRowSeparator(.hidden)
                                ForEach(items) { row in
                                    Button { open(row) } label: {
                                        InboxRowContent(
                                            row: row, request: try? store.request(for: row),
                                            files: surface.workspace.media,
                                            refreshes: surface.workspace.manualRefreshes
                                        )
                                    }
                                    .buttonStyle(ReaderButton(
                                        selected: surface.highlight?.id == row.id, row: true
                                    ))
                                    .listRowInsets(EdgeInsets())
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                                    .overlay(alignment: .bottom) {
                                        if items.last?.id != row.id {
                                            ReaderDivider().padding(.horizontal, Appearance.inset)
                                        }
                                    }
                                    .accessibilityAddTraits(surface.highlight?.id == row
                                        .id ? .isSelected : [])
                                    .id(row.id)
                                }
                                if section == .reference {
                                    ForEach(unsupported.indices, id: \.self) { index in
                                        UnsupportedRow(envelope: unsupported[index])
                                    }
                                }
                            }
                        }
                    }
                }
                .contentMargins(.horizontal, 0, for: .scrollContent)
                .listStyle(.plain)
                .scrollIndicators(surface.detached ? .automatic : .hidden)
                .scrollContentBackground(.hidden)
                .focusable()
                .focused($navigating)
                .onAppear { navigating = !surface.detached }
                .onKeyPress(.return) {
                    guard let row = surface.highlight else { return .ignored }
                    open(row)
                    return .handled
                }
                .onKeyPress(keys: [.upArrow, .downArrow], phases: .all) { press in
                    moving = press.phase != .up
                    if moving, let next = buffer.neighbor(
                        of: surface.highlight?.id,
                        down: press.key == .downArrow
                    ) {
                        surface.highlight = next
                        proxy.scrollTo(next.id)
                    }
                    return .handled
                }
                .onChange(of: navigating) { _, focused in
                    if !focused {
                        moving = false
                    }
                }
                .onDisappear { moving = false }
                .onHover { hovering = $0 }
                .onScrollPhaseChange { _, phase in scrolling = phase.isScrolling }
                .onChange(of: rows, initial: true) { _, next in
                    buffer.update(next, holding: !buffer.rows.isEmpty && held)
                }
                .onChange(of: held) { _, next in
                    if !next {
                        buffer.applyUpdates()
                    }
                }
                .onChange(of: buffer.rows) {
                    if let highlighted = surface.highlight {
                        let index = surface.anchorIndex
                        surface.highlight = buffer.rows.first { $0.id == highlighted.id }
                            ?? buffer.rows.prefix(index + 1).last
                        if let id = surface.highlight?.id {
                            proxy.scrollTo(id)
                        }
                    }
                }
                .onChange(of: surface.workspace.manualRefreshes) { buffer.update(
                    rows,
                    holding: false
                ) }
                .onChange(of: store.filter) { buffer.update(rows, holding: false) }
                .overlay {
                    if buffer.rows.isEmpty, unsupported.isEmpty {
                        InboxEmpty(store: store) {
                            Task { await surface.workspace.refreshManually() }
                        } repair: { surface.workspace.coordinator?.panel.visit(.pairing) }
                    }
                }
            }
        }
    }

    private var filters: some View {
        VStack(spacing: 4) {
            if store.failure != nil, store.hasCache || !unsupported.isEmpty {
                SyncBanner(store: store) {
                    Task { await surface.workspace.refreshManually() }
                } repair: { surface.workspace.coordinator?.panel.visit(.pairing) }
            } else {
                InboxSummary(store: store)
            }
            if surface.detached {
                InboxMenus(store: store)
            }
            if surface.detached || surface.searching {
                TextField("Search", text: $store.filter.search).textFieldStyle(.roundedBorder)
                    .focused($searching)
                    .onAppear { searching = !surface.detached }
            }
            if surface.stale || buffer.updateCount > 0 {
                Button(surface.stale ? "Reload" : "\(buffer.updateCount) updates") {
                    buffer.update(rows, holding: false)
                    surface.stale = false
                }
            }
        }.padding(.horizontal, Appearance.inset)
    }

    private func open(_ row: PendingDecisionSummary) {
        guard let current = try? store.currentRequest(for: row) else {
            surface.workspace.message = "Request unavailable. Reload the inbox."
            surface.stale = true
            return
        }
        surface.highlight = row
        surface.anchorIndex = buffer.rows.firstIndex { $0.id == row.id } ?? 0
        surface.workspace.coordinator?.panel.visit(.review(row.id))
        if current.revision.revision != row.expectedRevision {
            surface.changed = current.identity.requestId
        }
    }
}
