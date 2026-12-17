import MeatboxCore
import SwiftUI

private struct InboxSnapshot {
    let cache: InboxCache
    let freshness: SyncFreshness
    let unsynced: Set<RequestId>
}

private struct KeyedEnvelope: Identifiable {
    let id: String
    let envelope: UnsupportedEnvelope
}

struct IOSInboxView: View {
    @Bindable var app: IOSAppCoordinator
    @Bindable var store: InboxStore
    @Environment(\.scenePhase) private var phase
    @State private var changed: RequestId?
    @State private var anchor: RequestId?
    @State private var buffer = HitTargetStabilityBuffer()
    @State private var scrolling = false
    @State private var shown: InboxSnapshot?
    @FocusState private var navigating: Bool
    @State private var returned: RequestId?
    @State private var refreshes = 0

    var body: some View {
        NavigationStack(path: $app.path) {
            inboxContent
                .onChange(of: store.projection.rows, initial: true) { _, rows in
                    if appliesLive {
                        applyLive()
                    } else {
                        buffer.update(rows, holding: true)
                    }
                }
                .onChange(of: app.summaries.inputs(in: store), initial: true) { _, inputs in
                    app.summaries.update(inputs, in: store)
                }
                .onChange(of: store.cache.unsupported) {
                    if appliesLive {
                        applyLive()
                    }
                }
                .onChange(of: store.filter) { applyLive() }
                .task(id: store.cache.cursor) { await app.synced(store) }
                .task(id: store.projection.globalActionableCount) {
                    await app.notifications?.reconcile(store.cache, freshness: store.freshness)
                }
                .onChange(of: app.path, initial: true) { old, next in
                    guard old != next || !next.isEmpty else { return }
                    Task {
                        await app.notifications?.setActiveReview(
                            next.last,
                            surface: app.readerSurface
                        )
                    }
                    if next.isEmpty {
                        let oldIndex = buffer.visibleRows.firstIndex { $0.id == old.first } ?? 0
                        changed = nil
                        applyLive()
                        returned = buffer.rows.first { $0.id == old.first }?.id ??
                            buffer.visibleRows.prefix(oldIndex + 1).last?.id
                        anchor = returned
                    }
                }
                .task(id: deadline) {
                    guard let deadline else { return }
                    try? await Task.sleep(for: .seconds(deadline.timeIntervalSinceNow))
                    guard !Task.isCancelled else { return }
                    if scrolling {
                        buffer.update(store.projection.rows, holding: true)
                    } else {
                        advance()
                    }
                }
                .navigationDestination(for: RequestId.self) { id in
                    if let request = store.cache.requests[id], request.revision.state != .staged {
                        IOSReaderDestination(app: app, store: store, request: request,
                                             changed: $changed)
                            .id("\(id.stringValue):\(request.revision.revision)")
                    } else {
                        ContentUnavailableView("Request unavailable", systemImage: "tray")
                    }
                }
        }
        .task(id: phase == .active && !app.starting && app.notifications != nil) {
            guard phase == .active, !app.starting, !app.pairing, !app.joining,
                  let controller = app.notifications else { return }
            await controller.resumeReview()
            await controller.visitInbox()
        }
    }

    private var inboxContent: some View {
        searchableList
            .toolbar {
                if showsMenus {
                    ToolbarItem(placement: .topBarLeading) { InboxMenus(store: store) }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    let count = buffer.updateCount + envelopeUpdates
                    if count > 0 {
                        Button(count == 1 ? "1 update" : "\(count) updates") { applyLive() }
                            .disabled(scrolling)
                    }
                    Button("Settings", systemImage: "gearshape") {
                        app.confirmation = nil
                        app.settings = true
                    }
                }
            }
            .onScrollPhaseChange { _, phase in
                scrolling = switch phase {
                case .tracking, .interacting, .decelerating: true
                default: false
                }
            }
            .onChange(of: scrolling, initial: true) { _, scrolling in
                app.summaries.setHolding(scrolling)
                if !scrolling {
                    if buffer.rows.isEmpty {
                        applyLive()
                    } else {
                        advance()
                    }
                }
            }
            .refreshable {
                await app.refresh()
                refreshes += 1
                if !scrolling {
                    applyLive()
                }
            }
    }

    @ViewBuilder private var searchableList: some View {
        if store.hasCache || !app.unsupported.isEmpty {
            list.searchable(text: $store.filter.search,
                            placement: .navigationBarDrawer(displayMode: .always))
        } else {
            list
        }
    }
}

extension IOSInboxView {
    private var appliesLive: Bool {
        buffer.rows.isEmpty && (!scrolling || unsupported.isEmpty)
    }

    private func applyLive() {
        let live = InboxSnapshot(cache: store.cache, freshness: store.freshness,
                                 unsynced: store.unsynced)
        shown = live
        buffer.update(project(live, now: Date()), holding: false)
    }

    private func advance() {
        guard let shown else { return }
        buffer.update(project(shown, now: Date()), holding: false)
        buffer.update(store.projection.rows, holding: true)
    }

    private var envelopeUpdates: Int {
        let live = store.cache.unsupported
        let seen = shown?.cache.unsupported ?? [:]
        return Set(live.keys).union(seen.keys).filter { live[$0] != seen[$0] }.count
    }

    private func project(_ snapshot: InboxSnapshot, now: Date) -> [PendingDecisionSummary] {
        InboxOrdering.project(snapshot.cache, freshness: snapshot.freshness, filter: store.filter,
                              now: now, unsynced: snapshot.unsynced).rows
    }

    private var deadline: Date? {
        shown?.cache.nextInboxDeadline
    }

    private var unsupported: [KeyedEnvelope] {
        let fixtures = app.unsupported.indices.map {
            KeyedEnvelope(id: "fixture:\($0)", envelope: app.unsupported[$0])
        }
        let cached = (shown?.cache.unsupported ?? [:]).sorted { $0.key < $1.key }
            .map { KeyedEnvelope(id: $0.key, envelope: $0.value) }
        return (fixtures + cached).filter { store.filter.includes($0.envelope) }
    }

    @ViewBuilder private var notices: some View {
        InboxSummary(store: store, rows: buffer.rows)
        ForEach(pinnedChecks, id: \.identity.requestId) { request in
            Button {
                app.path = [request.identity.requestId]
            } label: {
                Label {
                    VStack(alignment: .leading) {
                        Text("Resume build check").font(.headline)
                        Text(request.presentation.question).font(.subheadline)
                    }
                } icon: {
                    Image(systemName: "checklist")
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .buttonStyle(.bordered)
            .focusEffectDisabled(false)
        }
    }

    @ViewBuilder private var content: some View {
        let envelopes = unsupported
        if buffer.rows.isEmpty, envelopes.isEmpty {
            InboxEmpty(store: store) {
                Task { await app.refresh() }
            } repair: { app.repair() }
                .listRowSeparator(.hidden)
        }
        ForEach(InboxSection.allCases, id: \.self) { section in
            let rows = buffer.rows.filter { $0.section == section }
            if !rows.isEmpty || (section == .reference && !envelopes.isEmpty) {
                Section {
                    entries(rows)
                    if section == .reference {
                        ForEach(envelopes) {
                            UnsupportedRow(envelope: $0.envelope).listRowSeparator(.hidden)
                        }
                    }
                } header: {
                    InboxHeading(section: section, rows: rows)
                        .padding(.horizontal, Appearance.rowInset)
                        .listRowInsets(EdgeInsets())
                }
                .listSectionSeparator(.hidden)
            }
        }
    }

    private func open(_ row: PendingDecisionSummary) {
        guard let live = try? store.currentRequest(for: row) else {
            app.error = "Request unavailable. Refresh the inbox."
            return
        }
        changed = live.revision.revision == row.expectedRevision ? nil : row.id
        anchor = nil
        returned = row.id
        app.path = [row.id]
    }

    private func entries(_ rows: [PendingDecisionSummary]) -> some View {
        let showProject = store.filter.project == nil && Set(buffer.rows.map(\.projectId)).count > 1
        return ForEach(rows) { row in
            let request = store.shownRequest(for: row, in: shown?.cache.requests ?? [:])
            IOSInboxRowView(
                row: row, request: request, files: app.attachments, refreshes: refreshes,
                summaries: app.summaries, showProject: showProject, selected: returned == row.id,
                focused: navigating && returned == row.id
            ) { open(row) }
                .id(row.id)
        }
    }
}

extension IOSInboxView {
    private var list: some View {
        ScrollViewReader { proxy in
            List {
                if let confirmation = app.confirmation, store.freshness == .live {
                    Label {
                        Text(confirmation)
                    } icon: {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }.listRowSeparator(.hidden)
                }
                if app.notifications?.needsFirstVisit == true {
                    Text(
                        "Decision notifications are on for this inbox."
                    ).listRowSeparator(.hidden)
                }
                notices.listRowSeparator(.hidden)
                content
            }
            .listStyle(.plain)
            .focusable(!buffer.visibleRows.isEmpty)
            .focusEffectDisabled()
            .focused($navigating)
            .onChange(of: navigating) { _, focused in
                if focused {
                    if returned == nil {
                        returned = buffer.visibleRows.first?.id
                    }
                    if let returned {
                        proxy.scrollTo(returned)
                    }
                }
            }
            .onChange(of: buffer.visibleRows) { old, visible in
                if visible.isEmpty {
                    navigating = false
                }
                if let returned, !visible.contains(where: { $0.id == returned }) {
                    let index = old.firstIndex { $0.id == returned } ?? 0
                    self.returned = visible.prefix(index + 1).last?.id
                    anchor = self.returned
                } else if navigating, returned == nil {
                    returned = visible.first?.id
                }
            }
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                guard let next = buffer.neighbor(of: returned, down: press.key == .downArrow)
                else { return .ignored }
                returned = next.id
                proxy.scrollTo(next.id)
                return .handled
            }
            .onKeyPress(.return) {
                guard let row = buffer.rows.first(where: { $0.id == returned })
                else { return .ignored }
                open(row)
                return .handled
            }
            .onChange(of: anchor) {
                if let anchor {
                    proxy.scrollTo(anchor)
                }
            }
        }
        .simultaneousGesture(TapGesture().onEnded { app.confirmation = nil })
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if !buffer.rows.isEmpty || !unsupported.isEmpty {
                    InboxFilterBar(store: store).padding(.horizontal, Appearance.inset)
                }
                if showsSyncBanner {
                    SyncBanner(store: store) { Task { await app.refresh() } } repair: {
                        app.repair()
                    }
                    .padding(.horizontal, Appearance.inset).padding(.vertical, 8)
                }
            }
            .background(.bar)
        }
        .navigationTitle("Inbox")
        .navigationBarTitleDisplayMode(.large)
    }

    private var showsSyncBanner: Bool {
        (store.failure != nil || store.freshness == .stale)
            && (store.hasCache || !app.unsupported.isEmpty)
    }

    private var showsMenus: Bool {
        !buffer.rows.isEmpty || !unsupported.isEmpty || store.filter != InboxFilter()
    }

    private var pinnedChecks: [DecisionRequest] {
        store.cache.requests.values.filter { request in
            guard case .buildCheck = request.interaction else { return false }
            return DeviceCheckActivityController.pinned(request)
        }
        .sorted { $0.identity.requestId.stringValue < $1.identity.requestId.stringValue }
    }
}
