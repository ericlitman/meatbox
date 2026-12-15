import MeatboxCore
import SwiftUI

private enum InboxTab: String, CaseIterable {
    case open = "Open"
    case waiting = "Waiting"
    case answered = "Answered"
    case history = "History"

    func includes(_ row: PendingDecisionSummary) -> Bool {
        switch self {
        case .open: row.section == .needsYou
        case .waiting: row.section == .waiting
        case .answered: row.group == .answered && row.waiting == nil
        case .history: row.group == .history && row.waiting == nil
        }
    }
}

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
    @Environment(\.dynamicTypeSize) private var type
    @State private var tab = InboxTab.open
    @State private var buffer = HitTargetStabilityBuffer()
    @State private var scrolling = false
    @State private var shown: InboxSnapshot?
    @State private var returned: RequestId?
    @State private var refreshes = 0

    var body: some View {
        NavigationStack(path: $app.path) {
            List {
                if app.firstSyncFailed {
                    Text("Paired · Couldn’t load inbox")
                    Button("Try again") { Task { await app.refresh() } }
                } else if let confirmation = app.confirmation {
                    Label(confirmation, systemImage: "checkmark.circle")
                }
                if app.notifications?.needsFirstVisit == true {
                    Text(
                        "Decision notifications are on for this inbox."
                    )
                }
                filters
                    .listRowSeparator(.hidden)
                content
            }
            .listStyle(.plain)
            .simultaneousGesture(TapGesture().onEnded { app.confirmation = nil })
            .navigationTitle("Inbox")
            .searchable(text: $store.filter.search, placement: .navigationBarDrawer)
            .toolbar {
                let count = buffer.updateCount + envelopeUpdates
                if count > 0 {
                    Button(count == 1 ? "1 update" : "\(count) updates") { applyLive() }
                        .disabled(scrolling)
                }
                Button("Settings", systemImage: "gearshape") { app.settings = true }
            }
            .onScrollPhaseChange { _, phase in
                scrolling = switch phase {
                case .tracking, .interacting, .decelerating: true
                default: false
                }
            }
            .onChange(of: scrolling) { _, active in
                if !active {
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
            .onChange(of: store.projection.rows, initial: true) { _, rows in
                if appliesLive {
                    applyLive()
                } else {
                    buffer.update(rows, holding: true)
                }
            }
            .onChange(of: store.cache.unsupported) {
                if appliesLive {
                    applyLive()
                }
            }
            .onChange(of: store.filter) { applyLive() }
            .task(id: store.cache.cursor) { await app.synced(store) }
            .onChange(of: app.path, initial: true) { old, next in
                guard old != next || !next.isEmpty else { return }
                Task {
                    await app.notifications?.setActiveReview(next.last, surface: app.readerSurface)
                }
                if next.isEmpty {
                    returned = old.last
                    applyLive()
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
                    IOSRequestReaderView(store: store, request: request, files: app.attachments,
                                         transport: app.sessions.transport)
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
        guard let cache = shown?.cache else { return nil }
        let now = Date()
        let expiries = cache.requests.values.compactMap { $0.revision.expiresAt?.instant }
        return (expiries + cache.snoozed.values).filter { $0 > now }.min()
    }

    private var unsupported: [KeyedEnvelope] {
        let term = store.filter.search.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = store.filter.project?.stringValue
        let fixtures = app.unsupported.indices.map {
            KeyedEnvelope(id: "fixture:\($0)", envelope: app.unsupported[$0])
        }
        let cached = (shown?.cache.unsupported ?? [:]).sorted { $0.key < $1.key }
            .map { KeyedEnvelope(id: $0.key, envelope: $0.value) }
        return (fixtures + cached).filter { keyed in
            let envelope = keyed.envelope
            let owner = envelope.raw["identity"]?["projectId"]?.string
            return (project == nil || owner == project) && (term.isEmpty || [
                envelope.title, envelope.summary,
            ].contains {
                $0?.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            })
        }
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 10) {
            if app.demo != nil {
                Text("Local preview").font(.caption.weight(.medium))
            }
            InboxStatus(display: store.projection.globalActionableCount)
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
            if type.isAccessibilitySize {
                Menu {
                    Picker("Show", selection: $tab) {
                        ForEach(InboxTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                } label: {
                    Label(tab.rawValue, systemImage: "line.3.horizontal.decrease.circle")
                        .frame(minHeight: 44)
                }
                .buttonStyle(.borderless)
            } else {
                Picker("Show", selection: $tab) {
                    ForEach(InboxTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(minHeight: 44)
            }
            projects
        }
    }

    @ViewBuilder private var content: some View {
        let rows = buffer.rows.filter(tab.includes)
        let references = buffer.rows.filter { $0.section == .forReference }
        let envelopes = unsupported
        let showReferences = tab == .open && (!references.isEmpty || !envelopes.isEmpty)
        if rows.isEmpty, !showReferences {
            ContentUnavailableView("No matching requests", systemImage: "tray")
                .listRowSeparator(.hidden)
        }
        entries(rows)
        if showReferences {
            Section("For reference") {
                entries(references)
                ForEach(envelopes) { keyed in
                    let envelope = keyed.envelope
                    VStack(alignment: .leading) {
                        Text(envelope.title ?? "Unsupported request").font(.headline)
                        if let summary = envelope.summary {
                            Text(summary)
                        }
                        Text(envelope.unsupportedReason).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func entries(_ rows: [PendingDecisionSummary]) -> some View {
        ForEach(rows) { row in
            let request = shown?.cache.requests[row.id]
                .flatMap { $0.revision.revision == row.expectedRevision ? $0 : nil }
            let files = app.attachments
            IOSInboxRowView(row: row, request: request, files: files, refreshes: refreshes) {
                guard (try? store.request(for: row)) != nil else {
                    app.error = "This request changed. Apply updates to see the new revision."
                    return
                }
                app.path = [row.id]
            }
            .listRowBackground(returned == row.id ? Color.accentColor.opacity(0.08) : Color.clear)
        }
    }
}

extension IOSInboxView {
    private var pinnedChecks: [DecisionRequest] {
        store.cache.requests.values.filter { request in
            guard case .buildCheck = request.interaction else { return false }
            return DeviceCheckActivityController.pinned(request)
        }
        .sorted { $0.identity.requestId.stringValue < $1.identity.requestId.stringValue }
    }

    private var projects: some View {
        let names = Dictionary(store.cache.requests.values.filter { $0.revision.state != .staged }
            .map { ($0.identity.projectId, $0.presentation.projectDisplay) },
            uniquingKeysWith: { first, _ in first })
        return ScrollView(.horizontal) {
            HStack {
                project("All", id: nil)
                ForEach(names.keys.sorted { $0.stringValue < $1.stringValue }, id: \.self) { key in
                    project(names[key] ?? key.stringValue, id: key)
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func project(_ name: String, id: ProjectId?) -> some View {
        let selected = store.filter.project == id
        return Button {
            store.filter.project = id
        } label: {
            HStack(spacing: 5) {
                if selected {
                    Image(systemName: "checkmark")
                }
                Text(name)
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(selected ? Color.accentColor.opacity(0.14) :
                Color(uiColor: .secondarySystemBackground), in: Capsule())
            .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct InboxStatus: View {
    let display: ActionableCountDisplay

    var body: some View {
        Group {
            switch display {
            case let .live(value): Text(value == 1 ? "1 needs you" : "\(value) need you")
            case let .stale(value):
                Label("Offline · \(value) at last sync", systemImage: "wifi.slash")
            case .unknownUnavailable: Label("Unavailable", systemImage: "wifi.exclamationmark")
            }
        }
        .font(.subheadline.weight(.medium))
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }
}
