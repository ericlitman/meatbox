import MeatboxCore
import SwiftUI

extension InboxStore {
    var inboxProjects: [ProjectId: String] {
        Dictionary(
            cache.requests.values.filter { $0.revision.state != .staged }
                .map { ($0.identity.projectId, $0.presentation.projectDisplay) },
            uniquingKeysWith: { first, _ in first }
        )
    }
}

extension InboxFilter {
    func scopeLabel(projects: [ProjectId: String]) -> String? {
        let name = project.map { projects[$0] ?? $0.stringValue }
        let labels = [section?.rawValue, name].compactMap(\.self)
        return labels.isEmpty ? nil : labels.joined(separator: " · ")
    }
}

struct InboxFilterBar: View {
    let store: InboxStore

    var body: some View {
        if let scope = store.filter.scopeLabel(projects: store.inboxProjects) {
            HStack {
                Text("Showing \(scope)").font(Appearance.metadata)
                Spacer()
                Button("Clear filters") {
                    store.filter.section = nil
                    store.filter.project = nil
                }
                .buttonStyle(.plain)
                .font(Appearance.metadata.weight(.semibold))
                .foregroundStyle(Color.meatbox)
                .frame(minHeight: Appearance.target)
            }
        }
    }
}

struct InboxMenus: View {
    @Bindable var store: InboxStore
    @Environment(\.palette) private var palette

    var body: some View {
        let projects = store.inboxProjects
        let keys = projects.keys.sorted { $0.stringValue < $1.stringValue }
        let section = store.filter.section?.rawValue ?? "All"
        let project = store.filter.project.flatMap { projects[$0] } ?? "All projects"
        let active = store.filter.section != nil || store.filter.project != nil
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
            Label("Filters", systemImage: active ? "line.3.horizontal.decrease.circle.fill" :
                "line.3.horizontal.decrease.circle").labelStyle(.iconOnly)
                .frame(width: Appearance.target, height: Appearance.target)
                .contentShape(Rectangle())
        }
        .accessibilityValue("\(section) · \(project)")
        #if os(macOS)
            .tint(active ? Color.meatbox : palette.detail)
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .frame(width: Appearance.target, height: Appearance.target)
            .help("Filters: \(section) · \(project)")
        #endif
    }
}

struct UnsupportedRow: View {
    let envelope: UnsupportedEnvelope
    @State private var inspecting = false
    @FocusState private var focused: Bool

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
        .focused($focused)
        .overlay {
            if focused {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.meatbox, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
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
            let query = store.filter.search.trimmingCharacters(in: .whitespacesAndNewlines)
            let scope = store.filter.scopeLabel(projects: store.inboxProjects)
            let clearLabel = switch (query.isEmpty, scope == nil) {
            case (false, false): "Clear search and filters"
            case (false, true): "Clear search"
            case (true, _): "Clear filters"
            }
            ContentUnavailableView {
                Label("No matches", systemImage: "magnifyingglass")
            } description: {
                switch (query.isEmpty, scope) {
                case let (false, scope?): Text("“\(query)” in \(scope)")
                case (false, nil): Text("“\(query)”")
                case let (true, scope?): Text("Showing \(scope)")
                case (true, nil): EmptyView()
                }
            } actions: {
                Button(clearLabel) { store.filter = InboxFilter() }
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

struct InboxHeading: View {
    let section: InboxSection
    let rows: [PendingDecisionSummary]
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if section == .toAnswer {
                Text(section.rawValue).font(Appearance.subject).foregroundStyle(palette.text)
                Text(rows.filter(\.counted).count, format: .number)
                    .font(Appearance.subject).monospacedDigit().foregroundStyle(Color.meatbox)
            } else {
                Text(section.rawValue).font(Appearance.metadata).foregroundStyle(palette.metadata)
            }
        }
        .textCase(nil)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

struct InboxSummary: View {
    let store: InboxStore
    let rows: [PendingDecisionSummary]

    var body: some View {
        let caughtUp = store.projection.globalActionableCount == .live(0)
        let hasDecisions = rows.contains { $0.section == .toAnswer }
        if caughtUp, !rows.isEmpty, !hasDecisions, store.filter == InboxFilter() {
            Text("Nothing to answer")
                .font(Appearance.metadata)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension SyncFailure {
    var symbol: String {
        switch self {
        case .noNetwork: "wifi.slash"
        case .serverUnreachable: "server.rack"
        case .unauthorized: "lock"
        case .serverUpdateRequired: "arrow.triangle.2.circlepath"
        case .other: "exclamationmark.triangle"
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
        let showsRecovery = store.failure == .unauthorized
            || store.failure == .serverUpdateRequired
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Label(store.syncLabel,
                      systemImage: store.failure?.symbol ?? "clock.arrow.circlepath")
                    .monospacedDigit().foregroundStyle(Appearance.detail)
                    .accessibilityHint(showsRecovery ? "" : store.syncFailure.recovery)
                if showsRecovery {
                    Text(store.syncFailure.recovery)
                }
            }
            .font(.footnote)
            Spacer(minLength: 0)
            SyncAction(failure: store.failure, refresh: refresh, repair: repair)
                .buttonStyle(.bordered).fixedSize()
        }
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
        Label("Not sent · \(Self.reason(code))", systemImage: "exclamationmark.triangle")
    }

    static func reason(_ code: String) -> String {
        switch code {
        case "outdated_image": "Image changed since you marked it"
        case "stale_revision": "The request changed before this arrived"
        case "stop_unsupported": "Update the Meatbox server to stop waiting"
        default: code.replacingOccurrences(of: "_", with: " ")
        }
    }
}

struct QuestionLines: View {
    let question: ClarificationQuestion

    var body: some View {
        let lines = question.lines
        ForEach(lines.indices, id: \.self) { Text(lines[$0]).fontWeight(.medium) }
    }
}

struct ReplyLines: View {
    let lines: [String]

    var body: some View {
        ForEach(lines.indices, id: \.self) { Text(lines[$0]) }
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
