import MeatboxCore
import SwiftUI

struct InboxMenus: View {
    @Bindable var store: InboxStore

    var body: some View {
        let projects = Dictionary(
            store.cache.requests.values.filter { $0.revision.state != .staged }
                .map { ($0.identity.projectId, $0.presentation.projectDisplay) },
            uniquingKeysWith: { first, _ in first }
        )
        let keys = projects.keys.sorted { $0.stringValue < $1.stringValue }
        let section = store.filter.section?.rawValue ?? "All"
        let project = store.filter.project.flatMap { projects[$0] } ?? "All projects"
        Menu {
            Picker("Section", selection: $store.filter.section) {
                Text("All sections").tag(InboxSection?.none)
                ForEach(InboxSection.allCases, id: \.self) { section in
                    Text(section.rawValue).tag(Optional(section))
                }
            }.pickerStyle(.inline)
            Divider()
            Picker("Project", selection: $store.filter.project) {
                Text("All projects").tag(ProjectId?.none)
                ForEach(keys, id: \.self) { key in
                    if let name = projects[key] {
                        Text(name).tag(Optional(key))
                    }
                }
            }.pickerStyle(.inline)
        } label: {
            #if os(macOS)
                Text("\(section) · \(project)").lineLimit(1).font(Appearance.metadata)
            #else
                let active = store.filter.section != nil || store.filter.project != nil
                Label("Filters", systemImage: active ? "line.3.horizontal.decrease.circle.fill" :
                    "line.3.horizontal.decrease.circle").labelStyle(.iconOnly)
            #endif
        }
        .accessibilityValue("\(section) · \(project)")
        #if os(macOS)
            .menuStyle(.borderlessButton).menuIndicator(.visible)
            .padding(.horizontal, 6).frame(minHeight: Appearance.target)
            .background(.quaternary, in: Capsule())
        #endif
    }
}

struct UnsupportedRow: View {
    let envelope: UnsupportedEnvelope
    @State private var inspecting = false

    var body: some View {
        Button { inspecting = true } label: {
            VStack(alignment: .leading, spacing: 8) {
                content
                Label("Update Meatbox", systemImage: "arrow.up.circle")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $inspecting) {
            VStack(alignment: .leading, spacing: 16) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        content
                        Text("Update Meatbox").font(.headline)
                        Text(envelope.unsupportedReason)
                    }.textSelection(.enabled)
                }
                Button("Done") { inspecting = false }.keyboardShortcut(.cancelAction)
            }
            .padding()
            .frame(minWidth: 280, minHeight: 240)
        }
    }

    @ViewBuilder private var content: some View {
        let raw = envelope.raw["revision"]?["receivedAt"]?.string
        if let raw, let received = try? Timestamp(raw) {
            Text(received.date.inboxTimestamp).font(.caption)
        }
        Text(envelope.title ?? "Unsupported request").font(.headline)
        if let summary = envelope.summary {
            Text(summary)
        }
    }
}

struct InboxEmpty: View {
    let store: InboxStore
    let refresh: () -> Void
    var repair: (() -> Void)?

    var body: some View {
        let canFilter = store.filter != InboxFilter() && store.cache.cursor != nil
        if store.refreshing, store.failure == nil, store.freshness != .live {
            ProgressView("Loading inbox…")
        } else if canFilter, store.freshness == .live || store.hasCache {
            ContentUnavailableView {
                Label("No matches", systemImage: "magnifyingglass")
            } actions: {
                Button("Clear filters") { store.filter = InboxFilter() }
            }
        } else if store.freshness == .live {
            ContentUnavailableView("You’re caught up", systemImage: "tray")
        } else {
            ContentUnavailableView {
                Label(store.syncFailure.title, systemImage: store.syncFailure.symbol)
            } description: {
                Text(store.syncFailure.recovery)
            } actions: {
                SyncAction(failure: store.failure, refresh: refresh, repair: repair)
                    .buttonStyle(.bordered)
            }
        }
    }
}

private struct SyncAction: View {
    let failure: SyncFailure?
    let refresh: () -> Void
    let repair: (() -> Void)?

    var body: some View {
        if failure != .unauthorized {
            Button("Try Again", action: refresh)
        } else if let repair {
            Button("Pair Again", action: repair)
        }
    }
}

struct RowStatus: View {
    let row: PendingDecisionSummary

    var body: some View {
        if row.updated {
            Text("Updated \(row.updatedAt.date.inboxTimestamp)").monospacedDigit()
        }
        if row.status != .open, row.status != .reference {
            StatusPill(status: row.status)
        }
        if row.muted {
            Label("Muted", systemImage: "bell.slash")
        }
        if row.snoozed {
            Label("Snoozed", systemImage: "moon")
        }
    }
}

struct InboxSummary: View {
    let store: InboxStore

    var body: some View {
        let projection = store.projection
        let caughtUp = projection.globalActionableCount == .live(0)
        if caughtUp, !projection.rows.isEmpty, store.filter == InboxFilter() {
            Text("Nothing to answer")
                .font(Appearance.metadata)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension SyncFailure {
    var title: String {
        switch self {
        case .noNetwork: "You’re offline"
        case .serverUnreachable: "Can’t reach your server"
        case .unauthorized: "This device was disconnected"
        case .other: "Couldn’t load inbox"
        }
    }

    var symbol: String {
        switch self {
        case .noNetwork: "wifi.slash"
        case .serverUnreachable: "server.rack"
        case .unauthorized: "lock"
        case .other: "exclamationmark.triangle"
        }
    }

    var recovery: String {
        switch self {
        case .noNetwork: "Check your connection and try again."
        case let .serverUnreachable(host): "Check that Meatbox is running on \(host)."
        case .unauthorized: "Pair this device again to keep receiving decisions."
        case .other: "Try again in a moment."
        }
    }
}

extension InboxStore {
    var syncFailure: SyncFailure {
        failure ?? .other
    }

    var hasCache: Bool {
        !cache.requests.isEmpty || !cache.unsupported.isEmpty
    }

    var syncLabel: String {
        let summary = switch failure {
        case nil: refreshing ? "Checking connection…" : "Saved inbox"
        case .noNetwork?: "Offline"
        case .serverUnreachable?: "Can’t reach server"
        case let failure?: failure.title
        }
        guard let lastRefresh else { return summary }
        return "\(summary) · Last synced \(lastRefresh.inboxTimestamp)"
    }
}

struct SyncBanner: View {
    let store: InboxStore
    let refresh: () -> Void
    var repair: (() -> Void)?

    var body: some View {
        let unauthorized = store.failure == .unauthorized
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Label(store.syncLabel,
                      systemImage: store.failure?.symbol ?? "clock.arrow.circlepath")
                    .monospacedDigit().foregroundStyle(Appearance.detail)
                    .accessibilityHint(unauthorized ? "" : store.syncFailure.recovery)
                if unauthorized {
                    Text(SyncFailure.unauthorized.recovery)
                }
            }
            .font(.footnote)
            Spacer(minLength: 0)
            SyncAction(failure: store.failure, refresh: refresh, repair: repair)
                .buttonStyle(.bordered).fixedSize()
        }
    }
}

extension InboxSection {
    func heading(_ rows: [PendingDecisionSummary]) -> String {
        self == .toAnswer ? "\(rawValue) · \(rows.filter(\.counted).count)" : rawValue
    }
}

struct RevisionNotice: View {
    let request: DecisionRequest
    let review: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label("This request changed", systemImage: "arrow.triangle.2.circlepath")
                Text(request.presentation.question).font(Appearance.question)
                if let change = request.revision.changeSummary {
                    Text(change)
                }
                if let summary = request.presentation.summary {
                    Text(summary)
                }
                Button("Review changes", action: review)
            }.padding()
        }
    }
}

struct NotSentNotice: View {
    let code: String

    var body: some View {
        Label("Not sent · \(code.replacingOccurrences(of: "_", with: " "))",
              systemImage: "exclamationmark.triangle")
    }
}

struct ProjectMuteButton: View {
    let store: InboxStore
    let project: ProjectId
    @State private var problem: String?

    var body: some View {
        let muted = store.cache.muted.contains(project)
        Button(muted ? "Unmute project" : "Mute project") {
            Task {
                do {
                    try await store.perform { try await $0.mute(project, muted: !muted) }
                    problem = nil
                } catch { problem = error.localizedDescription }
            }
        }
        .buttonStyle(.borderless)
        if let problem {
            Text(problem)
        }
    }
}
