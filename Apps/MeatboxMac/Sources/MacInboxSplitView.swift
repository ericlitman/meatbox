import MeatboxCore
import SwiftUI

struct MacQueueView: View {
    enum Place {
        case page, sidebar, hidden
    }

    @Bindable var store: InboxStore
    let surface: MacSurface
    let place: Place
    @State private var buffer = HitTargetStabilityBuffer<[RequestId: DecisionRequest]>([:])
    @State private var scroll = ListScrollHold()
    @State private var scrollPause: Task<Void, Never>?
    @State private var moving = false
    @FocusState private var searching: Bool
    @FocusState private var navigating: Bool
    @FocusState private var focusedRow: RequestId?
    @Environment(\.palette) private var palette
    private var summaries: InboxRowSummaries {
        surface.workspace.summaries
    }

    private var showing: Bool {
        place != .hidden
    }

    private var held: Bool {
        scroll.isScrolling || moving
    }

    private var contents: (rows: [PendingDecisionSummary], recent: RecentAnsweredHistory?) {
        let projection = store.projection
        guard store.filter == InboxFilter() else { return (projection.rows, nil) }
        let recent = InboxOrdering.recentAnswered(projection, cache: store.cache)
        let rows = projection[.toAnswer] + recent.visible + projection[.reference]
        return (rows, recent)
    }

    private var unsupported: [UnsupportedEnvelope] {
        (surface.workspace.unsupported
            + store.cache.unsupported.sorted { $0.key < $1.key }.map(\.value))
            .filter(store.filter.includes)
    }

    var body: some View {
        let (rows, recent) = contents
        let hasHistory = (recent?.totalCount ?? 0) > 0
        let canUndo = recent != nil && store.canUndoClearRecentHistory
        VStack(spacing: 0) {
            filters
            ScrollViewReader { proxy in
                List {
                    let showProject = store.filter.project == nil &&
                        Set(buffer.rows.map(\.projectId)).count > 1
                    ForEach(InboxSection.allCases, id: \.self) { section in
                        let items = buffer.rows.filter { $0.section == section }
                        let reference = section == .reference && !unsupported.isEmpty
                        let history = section == .answered && hasHistory
                        if !items.isEmpty || reference || history {
                            heading(section, items: items, recent: recent)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, Appearance.rowInset)
                                .padding(.top, 20).padding(.bottom, 8)
                                .listRowInsets(EdgeInsets()).listRowSeparator(.hidden)
                            ForEach(items) { row in
                                entry(row, showProject: showProject).id(row.id)
                            }
                            if section == .reference {
                                ForEach(unsupported.indices, id: \.self) { index in
                                    UnsupportedRow(envelope: unsupported[index])
                                        .listRowSeparator(.hidden)
                                }
                            }
                        }
                    }
                }
                .contentMargins(.horizontal, 0, for: .scrollContent)
                .listStyle(.plain)
                .scrollIndicators(.never)
                .scrollContentBackground(.hidden)
                .focusable(!buffer.visibleRows.isEmpty)
                .focusEffectDisabled()
                .focused($navigating)
                .onAppear { navigating = !surface.detached && !rows.isEmpty }
                .onKeyPress(.return) {
                    guard showing, let row = buffer.visibleRows.first(where: {
                        $0.id == surface.highlight?.id
                    }) else { return .ignored }
                    open(row)
                    return .handled
                }
                .onKeyPress(keys: [.upArrow, .downArrow], phases: .all) { press in
                    guard showing else { return .ignored }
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
                    if focused {
                        if surface.highlight == nil {
                            surface.highlight = buffer.visibleRows.first
                        }
                        if let id = surface.highlight?.id {
                            proxy.scrollTo(id)
                        }
                    } else {
                        moving = false
                    }
                }
                .onAppear { Task { await surface.workspace.refresh() } }
                .onDisappear { release() }
                .onChange(of: place) {
                    if place != .page {
                        navigating = false
                        searching = false
                        focusedRow = nil
                        release()
                    }
                    if showing {
                        Task { await surface.workspace.refresh() }
                        if let id = surface.highlight?.id {
                            Task { @MainActor in proxy.scrollTo(id) }
                        }
                    }
                }
                .onListScroll(NSScrollView.willStartLiveScrollNotification) {
                    scrolled { $0.began(); return nil }
                }
                // AppKit sends no start or end for a mouse wheel.
                .onListScroll(NSScrollView.didLiveScrollNotification) { scrolled { $0.moved() } }
                .onListScroll(NSScrollView.didEndLiveScrollNotification) {
                    scrolled { $0.ended(); return nil }
                }
                .onChange(of: rows, initial: true) { _, next in
                    buffer.update(next, shown: store.cache.requests)
                }
                .onChange(of: held, initial: true) { _, held in
                    summaries.setHolding(held)
                    buffer.holding = held
                }
                .onChange(of: buffer.visibleRows) { old, visible in
                    if visible.isEmpty {
                        navigating = false
                    } else if old.isEmpty, !surface.detached, !searching {
                        Task { @MainActor in
                            if !buffer.visibleRows.isEmpty, !surface.detached, !searching {
                                navigating = true
                            }
                        }
                    }
                    if let highlighted = surface.highlight {
                        let index = old.firstIndex { $0.id == highlighted.id } ?? surface
                            .anchorIndex
                        let next = visible.first { $0.id == highlighted.id }
                            ?? visible.prefix(index + 1).last
                        surface.highlight = next
                        if let id = next?.id, old.isEmpty || id != highlighted.id {
                            Task { @MainActor in proxy.scrollTo(id) }
                        }
                    } else if navigating {
                        surface.highlight = visible.first
                    }
                }
                .onChange(of: surface.workspace.manualRefreshes) { showLive(rows) }
                .onChange(of: store.filter) { showLive(rows) }
                .overlay {
                    if buffer.rows.isEmpty, unsupported.isEmpty, !hasHistory, !canUndo {
                        InboxEmpty(store: store) {
                            Task { await surface.workspace.refreshManually() }
                        } repair: { surface.workspace.coordinator?.panel.visit(.pairing) }
                    }
                }
            }
        }
        .onChange(of: surface.searching) { _, active in
            let wasSearching = searching
            searching = active
            if showing, !active, wasSearching, !buffer.visibleRows.isEmpty {
                navigating = true
            }
        }
    }
}

private extension View {
    func onListScroll(_ name: Notification.Name, perform: @escaping () -> Void) -> some View {
        onReceive(NotificationCenter.default.publisher(for: name)) { notification in
            let scrollView = notification.object as? NSScrollView
            if scrollView?.documentView is NSTableView {
                perform()
            }
        }
    }
}

extension MacQueueView {
    private func release() {
        moving = false
        scrolled { $0.reset(); return nil }
        summaries.setHolding(false)
        buffer.holding = false
    }

    private func scrolled(_ event: (inout ListScrollHold) -> Duration?) {
        scrollPause?.cancel()
        guard let pause = event(&scroll) else { return }
        scrollPause = Task {
            try? await Task.sleep(for: pause)
            if !Task.isCancelled {
                scroll.settled()
            }
        }
    }

    private func heading(
        _ section: InboxSection, items: [PendingDecisionSummary], recent: RecentAnsweredHistory?
    ) -> some View {
        HStack {
            InboxHeading(section: section, rows: items)
            if section == .answered, let recent {
                Spacer()
                if items.contains(where: { $0.settledIdentity != nil }) {
                    Button("Clear recent history") {
                        updateHistory { try await store.clearRecentHistory(items) }
                    }
                }
                if recent.hiddenCount > 0 {
                    Button("View all") { store.filter.section = .answered }
                }
            }
        }
        .font(Appearance.metadata)
        .buttonStyle(.borderless)
    }

    private func updateHistory(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await action()
                showLive(contents.rows)
            } catch {
                surface.workspace.message = error.localizedDescription
            }
        }
    }

    private func entry(_ row: PendingDecisionSummary, showProject: Bool) -> some View {
        let selected = surface.highlight?.id == row.id
        let focused = (selected && navigating) || focusedRow == row.id
        let request = store.shownRequest(for: row, in: buffer.shown)
        let summary = summaries.text(for: row, request: request, in: store)
        return Button { open(row) } label: {
            InboxRowContent(
                row: row, request: request, files: surface.workspace.media,
                refreshes: surface.workspace.manualRefreshes, summary: summary,
                showProject: showProject, focused: focused
            )
        }
        .buttonStyle(InboxRowButton(selected: selected, focused: focused))
        .focused($focusedRow, equals: row.id)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func showLive(_ next: [PendingDecisionSummary]) {
        buffer.show(next, shown: store.cache.requests)
    }

    private var searchField: some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(palette.metadata)
                .accessibilityHidden(true)
            TextField("Search", text: $store.filter.search).textFieldStyle(.plain)
                .focused($searching)
            if !store.filter.search.isEmpty {
                Button("Clear search", systemImage: "xmark.circle.fill") {
                    store.filter.search = ""
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(palette.metadata)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(palette.well, in: shape)
        .overlay { shape.strokeBorder(palette.separator) }
    }

    private var filters: some View {
        VStack(spacing: 4) {
            if store.failure != nil, store.hasCache || !unsupported.isEmpty {
                SyncBanner(store: store) {
                    Task { await surface.workspace.refreshManually() }
                } repair: { surface.workspace.coordinator?.panel.visit(.pairing) }
            } else {
                InboxSummary(store: store, rows: buffer.rows)
            }
            if store.filter == InboxFilter(), store.canUndoClearRecentHistory {
                HStack {
                    Text("Recent history cleared")
                    Spacer()
                    Button("Undo") { updateHistory { try await store.undoClearRecentHistory() } }
                        .buttonStyle(.borderless)
                }
                .font(Appearance.metadata)
            }
            if surface.detached || surface.searching || !store.filter.search.isEmpty {
                HStack(spacing: 4) {
                    searchField
                        .onAppear { searching = surface.searching }
                        .onChange(of: searching) { _, focused in surface.searching = focused }
                    if surface.detached {
                        InboxMenus(store: store)
                        Button {
                            Task { await surface.workspace.refreshManually() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .frame(width: Appearance.target, height: Appearance.target)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless).accessibilityLabel("Refresh").help("Refresh (⌘R)")
                    }
                }
            }
            if !buffer.rows.isEmpty || !unsupported.isEmpty {
                InboxFilterBar(store: store)
                    .padding(.horizontal, surface.attachedEar == 0 ? 10 : 0)
            }
            if surface.stale {
                Button("Reload") {
                    showLive(contents.rows)
                    surface.stale = false
                }
            }
        }.padding(.horizontal, Appearance.inset + surface.attachedEar)
    }

    private func open(_ row: PendingDecisionSummary) {
        guard let current = try? store.currentRequest(for: row) else {
            surface.workspace.message = "Request unavailable. Reload the inbox."
            surface.stale = true
            return
        }
        surface.highlight = row
        surface.anchorIndex = buffer.visibleRows.firstIndex { $0.id == row.id } ?? 0
        surface.workspace.coordinator?.panel.visit(.review(row.id))
        if current.revision.revision != row.expectedRevision {
            surface.changed = current.identity.requestId
        }
    }
}
