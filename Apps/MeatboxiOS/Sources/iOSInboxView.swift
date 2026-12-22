import MeatboxCore
import SwiftUI

struct InboxSnapshot {
    let cache: InboxCache
    let freshness: SyncFreshness
    let draftNotices: [RequestId: DraftNotice]
}

struct KeyedEnvelope: Identifiable {
    let id: String
    let envelope: UnsupportedEnvelope
}

struct IOSInboxView: View {
    @Bindable var app: IOSAppCoordinator
    @Bindable var store: InboxStore
    @Environment(\.scenePhase) private var phase
    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    @AccessibilityFocusState var sampleLabelFocused: Bool
    @AccessibilityFocusState private var settingsButtonFocused: Bool
    @State private var changed: RequestId?
    @State private var anchor: RequestId?
    @State var buffer = HitTargetStabilityBuffer<InboxSnapshot?>(nil)
    @State private var scrolling = false
    @State private var returned: RequestId?
    @State private var refreshes = 0

    var body: some View {
        let inputs = app.summaries.inputs(in: store, unfiltered: true)
        NavigationStack(path: $app.path) {
            inboxContent
                .onChange(of: store.projection.rows, initial: true) { receiveLive() }
                .onChange(of: inputs, initial: true) { _, inputs in
                    app.summaries.update(inputs, in: store)
                }
                .onChange(of: store.cache.unsupported) { receiveLive() }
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
                    receiveLive()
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
        }
    }

    private var inboxContent: some View {
        searchableList
            .toolbar {
                if showsMenus {
                    ToolbarItem(placement: .topBarLeading) { InboxMenus(store: store) }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") {
                        app.confirmation = nil
                        app.settings = true
                    }
                    .accessibilityFocused($settingsButtonFocused)
                }
            }
            .onAppear {
                if app.interactiveDemo {
                    sampleLabelFocused = true
                }
            }
            .onChange(of: app.settings) { old, next in
                if old, !next, app.interactiveDemo {
                    settingsButtonFocused = true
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
                buffer.holding = scrolling
            }
            .refreshable {
                await app.refresh()
                refreshes += 1
                receiveLive()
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
    private var live: InboxSnapshot {
        InboxSnapshot(
            cache: store.cache,
            freshness: store.freshness,
            draftNotices: store.draftNotices
        )
    }

    private func applyLive() {
        let snapshot = live
        buffer.show(contents(snapshot, now: Date()).rows, shown: snapshot)
    }

    private func receiveLive() {
        let snapshot = live
        buffer.update(contents(snapshot, now: Date()).rows, shown: snapshot)
    }

    private func updateHistory(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await action()
                applyLive()
            } catch {
                app.error = error.localizedDescription
            }
        }
    }

    private func contents(
        _ snapshot: InboxSnapshot, now: Date
    ) -> (rows: [PendingDecisionSummary], recent: RecentAnsweredHistory?) {
        let result = InboxOrdering.project(snapshot.cache, freshness: snapshot.freshness,
                                           filter: store.filter, now: now,
                                           draftNotices: snapshot.draftNotices)
        guard store.filter == InboxFilter() else { return (result.rows, nil) }
        let recent = InboxOrdering.recentAnswered(result, cache: snapshot.cache, now: now)
        let rows = result[.toAnswer] + recent.visible + result[.reference]
        return (rows, recent)
    }

    private var deadline: Date? {
        buffer.shown?.cache.nextInboxDeadline
    }

    var unsupported: [KeyedEnvelope] {
        let fixtures = app.unsupported.indices.map {
            KeyedEnvelope(id: "fixture:\($0)", envelope: app.unsupported[$0])
        }
        let cached = (buffer.shown?.cache.unsupported ?? [:]).sorted { $0.key < $1.key }
            .map { KeyedEnvelope(id: $0.key, envelope: $0.value) }
        return (fixtures + cached).filter { store.filter.includes($0.envelope) }
    }

    @ViewBuilder private var notices: some View {
        InboxSummary(store: store, rows: buffer.rows)
        if store.filter == InboxFilter(), store.canUndoClearRecentHistory {
            HStack {
                Text("Recent history cleared")
                Spacer()
                Button("Undo") { updateHistory { try await store.undoClearRecentHistory() } }
                    .buttonStyle(.borderless)
            }
            .font(Appearance.metadata)
        }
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
        }
    }

    @ViewBuilder private var content: some View {
        let envelopes = unsupported
        let recent = contents(buffer.shown ?? live, now: Date()).recent
        let hasHistory = (recent?.totalCount ?? 0) > 0
        let canUndo = recent != nil && store.canUndoClearRecentHistory
        if buffer.rows.isEmpty, envelopes.isEmpty, !hasHistory, !canUndo {
            InboxEmpty(store: store) {
                Task { await app.refresh() }
            } repair: { app.repair() }
                .modifier(SampleCentered(active: centersSample, width: sampleRowWidth))
                .listRowSeparator(.hidden)
        }
        ForEach(InboxSection.allCases, id: \.self) { section in
            let rows = buffer.rows.filter { $0.section == section }
            let reference = section == .reference && !envelopes.isEmpty
            if !rows.isEmpty || reference || (section == .answered && hasHistory) {
                Section {
                    entries(rows)
                    if section == .reference {
                        ForEach(envelopes) {
                            UnsupportedRow(envelope: $0.envelope)
                                .modifier(SampleCentered(
                                    active: centersSample, width: sampleRowWidth,
                                    horizontalPadding: Appearance.rowInset
                                ))
                                .listRowSeparator(.hidden)
                        }
                    }
                } header: {
                    heading(section, rows: rows, recent: recent)
                        .padding(.horizontal, Appearance.rowInset)
                        .frame(maxWidth: centersSample ? sampleRowWidth : .infinity,
                               alignment: .leading)
                        .frame(maxWidth: .infinity)
                        .listRowInsets(EdgeInsets())
                }
                .listSectionSeparator(.hidden)
            }
        }
    }

    private func heading(
        _ section: InboxSection, rows: [PendingDecisionSummary], recent: RecentAnsweredHistory?
    ) -> some View {
        HStack {
            InboxHeading(section: section, rows: rows)
            if section == .answered, let recent {
                Spacer()
                if rows.contains(where: { $0.settledIdentity != nil }) {
                    Button("Clear recent history") {
                        updateHistory { try await store.clearRecentHistory(rows) }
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
            let request = store.shownRequest(for: row, in: buffer.shown?.cache.requests ?? [:])
            let summary = app.summaries.text(for: row, request: request, in: store)
            IOSInboxRowView(
                row: row, request: request, files: app.attachments, refreshes: refreshes,
                summary: summary, showProject: showProject, selected: returned == row.id
            ) { open(row) }
                .modifier(SampleCentered(active: centersSample, width: sampleRowWidth))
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
                sampleListRow
                notices
                    .modifier(SampleCentered(active: centersSample, width: sampleRowWidth,
                                             horizontalPadding: Appearance.rowInset))
                    .listRowSeparator(.hidden)
                content
            }
            .listStyle(.plain)
            .focusable(!buffer.visibleRows.isEmpty)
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
            sampleTopInset
        }
        .navigationTitle("Meatbox")
        .navigationBarTitleDisplayMode(.large)
    }

    var showsSyncBanner: Bool {
        (store.failure != nil || store.freshness == .stale)
            && (store.hasCache || !app.unsupported.isEmpty)
    }

    private var showsMenus: Bool {
        !buffer.rows.isEmpty || !unsupported.isEmpty || store.filter != InboxFilter()
    }
}
