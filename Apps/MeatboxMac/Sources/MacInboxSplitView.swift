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

struct MacInboxSplitView: View {
    let surface: MacSurface
    @Environment(\.colorScheme) private var scheme
    private var workspace: MacWorkspace {
        surface.workspace
    }

    var body: some View {
        VStack(spacing: 0) {
            if let message = workspace.message {
                HStack {
                    Label(message, systemImage: "exclamationmark.triangle")
                    Spacer()
                    Button("Dismiss") { workspace.message = nil }
                }.padding()
            }
            if let store = workspace.store {
                GeometryReader { geometry in
                    if geometry.size.width < 700 {
                        if surface.selection != nil {
                            detail(back: true)
                        } else {
                            sidebar(store)
                        }
                    } else {
                        NavigationSplitView {
                            sidebar(store).navigationSplitViewColumnWidth(min: 270, ideal: 340)
                        } detail: { detail(back: false) }
                    }
                }.id(ObjectIdentifier(store))
            } else if workspace.unsupported.isEmpty {
                ConnectionView(workspace: workspace)
            } else {
                List { unsupported }
            }
        }.background(Color(nsColor: .windowBackgroundColor)).tint(.meatbox)
    }

    private func sidebar(_ store: InboxStore) -> some View {
        VStack(spacing: 0) {
            MacQueueView(store: store, surface: surface, compact: false)
            Divider()
            HStack {
                ConnectionStatus(workspace: workspace)
                Spacer()
                Button("Settings", systemImage: "gearshape") { workspace.coordinator?.settings() }
                    .labelStyle(.iconOnly)
            }.buttonStyle(.borderless).padding(12)
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .foregroundStyle(scheme == .dark ? Color(white: 0.93) : Color(white: 0.10))
    }

    private func detail(back: Bool) -> some View {
        VStack(spacing: 0) {
            if let id = surface.selection {
                HStack {
                    if back {
                        Button("Inbox", systemImage: "chevron.left") { surface.select(nil) }
                    }
                    Spacer()
                    Button("Detach", systemImage: "macwindow.on.rectangle") {
                        workspace.coordinator?.detach(id)
                    }
                }.padding(12)
                Divider()
                MacReaderDestination(surface: surface)
            } else {
                ContentUnavailableView("Select a request", systemImage: "tray")
            }
        }
    }

    private var unsupported: some View {
        ForEach(workspace.unsupported.indices, id: \.self) { index in
            UnsupportedRow(envelope: workspace.unsupported[index])
        }
    }
}

private struct UnsupportedRow: View {
    let envelope: UnsupportedEnvelope

    var body: some View {
        VStack(alignment: .leading) {
            Text(envelope.title ?? "Unsupported request").font(.headline)
            if let summary = envelope.summary {
                Text(summary)
            }
            Text(envelope.unsupportedReason).foregroundStyle(.secondary)
        }
    }
}

private enum QueueFilter: String, CaseIterable {
    case all = "All", open = "Open", waiting = "Waiting", reference = "For reference"
    case answered = "Answered", history = "History"

    func includes(_ row: PendingDecisionSummary) -> Bool {
        switch self {
        case .all: true
        case .open: row.section == .needsYou
        case .waiting: row.section == .waiting
        case .reference: row.group == .reference
        case .answered: row.group == .answered
        case .history: row.group == .history
        }
    }
}

extension InboxSection {
    var label: String {
        switch self {
        case .needsYou: "Needs you"
        case .waiting: "Waiting"
        case .forReference: "For reference"
        case .outcomes: "Outcomes"
        }
    }
}

struct MacQueueView: View {
    @Bindable var store: InboxStore
    let surface: MacSurface
    let compact: Bool
    @State private var filter = QueueFilter.all
    @State private var compactFilter = InboxFilter()
    @State private var buffer = HitTargetStabilityBuffer()
    @State private var hovering = false
    @State private var scrolling = false
    @FocusState private var navigating: Bool

    private var criteria: Binding<InboxFilter> {
        compact ? $compactFilter : $store.filter
    }

    private var listSelection: Binding<RequestId?> {
        Binding(get: { surface.highlight?.id ?? surface.selection }, set: { select($0) })
    }

    private var held: Bool {
        hovering || scrolling || navigating
    }

    private var rows: [PendingDecisionSummary] {
        InboxOrdering.project(store.cache, freshness: store.freshness,
                              filter: criteria.wrappedValue, unsynced: store.unsynced)
            .rows.filter(filter.includes)
    }

    private var unsupported: [UnsupportedEnvelope] {
        surface.workspace.unsupported
            + store.cache.unsupported.sorted { $0.key < $1.key }.map(\.value)
    }

    private var projects: [ProjectId] {
        Set(store.cache.requests.values.map(\.identity.projectId)).sorted {
            $0.stringValue < $1.stringValue
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            filters
            List(selection: listSelection) {
                ForEach(InboxSection.allCases, id: \.self) { section in
                    let items = buffer.rows.filter { $0.section == section }
                    if !items.isEmpty {
                        Section(section.label) {
                            ForEach(items) { row in
                                MacInboxRow(row: row,
                                            expiry: store.cache.requests[row.id]?.revision
                                                .expiresAt)
                                    .tag(row.id)
                                    .simultaneousGesture(TapGesture().onEnded {
                                        openInWindow(row.id)
                                    })
                            }
                        }
                    }
                }
                ForEach(unsupported.indices, id: \.self) { index in
                    UnsupportedRow(envelope: unsupported[index])
                }
            }
            .contextMenu(forSelectionType: RequestId.self) { _ in } primaryAction: { ids in
                if let id = ids.first {
                    openInWindow(id)
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .focused($navigating)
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
            .onChange(of: buffer.rows) { _, next in dropHighlight(unless: next) }
            .onChange(of: filter) { buffer.update(rows, holding: false) }
            .onChange(of: criteria.wrappedValue) { buffer.update(rows, holding: false) }
            .overlay {
                if buffer.rows.isEmpty, unsupported.isEmpty {
                    ContentUnavailableView("No requests", systemImage: "tray")
                }
            }
        }
    }

    private var filters: some View {
        VStack(spacing: 10) {
            HStack {
                TextField("Search", text: criteria.search).textFieldStyle(.roundedBorder)
                if surface.stale || buffer.updateCount > 0 {
                    Button(surface.stale ? "Reload" : "\(buffer.updateCount) updates") {
                        buffer.update(rows, holding: false)
                        surface.stale = false
                    }
                }
            }
            HStack {
                Menu(criteria.wrappedValue.project.map(projectName) ?? "All projects") {
                    Picker("Project", selection: criteria.project) {
                        Text("All projects").tag(ProjectId?.none)
                        ForEach(projects, id: \.self) { id in
                            Text(projectName(id)).tag(Optional(id))
                        }
                    }.pickerStyle(.inline)
                }
                Spacer()
                Menu(filter.rawValue) {
                    Picker("Section", selection: $filter) {
                        ForEach(QueueFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.inline)
                }.fixedSize()
            }.menuStyle(.borderlessButton)
        }.padding(12)
    }

    private func projectName(_ id: ProjectId) -> String {
        let request = store.cache.requests.values.first { $0.identity.projectId == id }
        return request?.presentation.projectDisplay ?? id.stringValue
    }

    private func resolve(
        _ id: RequestId
    ) -> (row: PendingDecisionSummary, request: DecisionRequest)? {
        guard let row = buffer.rows.first(where: { $0.id == id }) else { return nil }
        guard let request = try? store.request(for: row) else {
            surface.stale = true
            return nil
        }
        return (row, request)
    }

    private func dropHighlight(unless rows: [PendingDecisionSummary]) {
        guard let highlight = surface.highlight else { return }
        let listed = rows.contains {
            $0.id == highlight.id && $0.expectedRevision == highlight.expectedRevision
        }
        if !listed {
            surface.highlight = nil
        }
    }

    private func openInWindow(_ id: RequestId) {
        guard compact, let resolved = resolve(id), !resolved.request.compact else { return }
        surface.workspace.coordinator?.open(id)
    }

    private func select(_ id: RequestId?) {
        surface.highlight = nil
        guard let id else {
            surface.select(nil)
            return
        }
        guard let resolved = resolve(id) else { return }
        if compact, !resolved.request.compact {
            surface.highlight = resolved.row
        } else {
            surface.select(id)
        }
    }
}
