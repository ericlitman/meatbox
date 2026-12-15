import MeatboxCore
import SwiftUI

extension Color {
    static let meatbox = Color(nsColor: NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor(srgbRed: 183 / 255, green: 165 / 255, blue: 1, alpha: 1)
        }
        return NSColor(srgbRed: 99 / 255, green: 75 / 255, blue: 198 / 255, alpha: 1)
    })
}

struct MacQueueView: View {
    @Bindable var store: InboxStore
    let surface: MacSurface
    @State private var buffer = HitTargetStabilityBuffer()
    @State private var hovering = false
    @State private var scrolling = false
    @State private var moving = false
    @FocusState private var navigating: Bool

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
                            Section(section.rawValue) {
                                ForEach(items) { row in
                                    Button { open(row) } label: {
                                        MacInboxRow(row: row)
                                            .padding(.horizontal, 12)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .listRowInsets(EdgeInsets())
                                    .listRowBackground(surface.highlight?.id == row.id
                                        ? Color.accentColor.opacity(0.16) : Color.clear)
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
                .listStyle(.inset)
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
                        }
                    }
                }
            }
        }
    }

    private var filters: some View {
        VStack(spacing: 10) {
            HStack {
                TextField("Search", text: $store.filter.search).textFieldStyle(.roundedBorder)
                if surface.stale || buffer.updateCount > 0 {
                    Button(surface.stale ? "Reload" : "\(buffer.updateCount) updates") {
                        buffer.update(rows, holding: false)
                        surface.stale = false
                    }
                }
            }
            InboxMenus(store: store).menuStyle(.borderlessButton)
        }.padding(.horizontal, 12)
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
