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

struct UnsupportedRow: View {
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
    @State private var filter = QueueFilter.all
    @State private var buffer = HitTargetStabilityBuffer()
    @State private var hovering = false
    @State private var scrolling = false
    @State private var moving = false
    @FocusState private var navigating: Bool

    private var criteria: Binding<InboxFilter> {
        $store.filter
    }

    private var listSelection: Binding<RequestId?> {
        Binding(get: { surface.highlight?.id ?? surface.selection }, set: { highlight($0) })
    }

    private var held: Bool {
        hovering || scrolling || moving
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
                                    .contentShape(Rectangle())
                                    .tag(row.id)
                                    .simultaneousGesture(TapGesture().onEnded {
                                        open(row.id)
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
                    open(id)
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .focused($navigating)
            .onAppear { navigating = !surface.detached }
            .onKeyPress(.return) {
                guard let row = surface.highlight else { return .ignored }
                open(row.id)
                return .handled
            }
            .onKeyPress(keys: [.upArrow, .downArrow], phases: .all) { press in
                moving = press.phase != .up
                return .ignored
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
            .onChange(of: buffer.rows) { _, next in dropHighlight(unless: next) }
            .onChange(of: filter) { buffer.update(rows, holding: false) }
            .onChange(of: surface.workspace.manualRefreshes) { buffer.update(rows, holding: false) }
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

    private func dropHighlight(unless rows: [PendingDecisionSummary]) {
        guard let highlight = surface.highlight else { return }
        let listed = rows.contains {
            $0.id == highlight.id && $0.expectedRevision == highlight.expectedRevision
        }
        if !listed {
            surface.highlight = nil
        }
    }

    private func highlight(_ id: RequestId?) {
        surface.highlight = buffer.rows.first { $0.id == id }
    }

    private func open(_ id: RequestId) {
        guard let row = buffer.rows.first(where: { $0.id == id }) else { return }
        guard (try? store.request(for: row)) != nil else {
            surface.stale = true
            return
        }
        surface.workspace.coordinator?.panel.visit(.review(id))
    }
}
