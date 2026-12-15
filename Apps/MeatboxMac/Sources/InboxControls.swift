import MeatboxCore
import SwiftUI

struct InboxMenus: View {
    @Bindable var store: InboxStore
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading))
            : AnyLayout(HStackLayout())
        let projects = Dictionary(
            store.cache.requests.values.filter { $0.revision.state != .staged }
                .map { ($0.identity.projectId, $0.presentation.projectDisplay) },
            uniquingKeysWith: { first, _ in first }
        )
        let keys = projects.keys.sorted { $0.stringValue < $1.stringValue }
        layout {
            Menu(store.filter.section?.rawValue ?? "All sections") {
                Picker("Section", selection: $store.filter.section) {
                    Text("All sections").tag(InboxSection?.none)
                    ForEach(InboxSection.allCases, id: \.self) { section in
                        Text(section.rawValue).tag(Optional(section))
                    }
                }.pickerStyle(.inline)
            }
            Spacer(minLength: 0)
            Menu(store.filter.project.flatMap { projects[$0] } ?? "All projects") {
                Picker("Project", selection: $store.filter.project) {
                    Text("All projects").tag(ProjectId?.none)
                    ForEach(keys, id: \.self) { key in
                        Text(projects[key] ?? key.stringValue).tag(Optional(key))
                    }
                }.pickerStyle(.inline)
            }
        }
        .frame(minHeight: 44)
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
            Text(received.date.formatted()).font(.caption)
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

    var body: some View {
        if store.filter != InboxFilter() {
            ContentUnavailableView {
                Label("No matches", systemImage: "magnifyingglass")
            } actions: {
                Button("Clear filters") { store.filter = InboxFilter() }
            }
        } else if store.freshness == .live {
            ContentUnavailableView("You’re caught up", systemImage: "tray")
        } else {
            ContentUnavailableView {
                Label("Couldn’t load inbox", systemImage: "wifi.slash")
            } actions: {
                Button("Retry", action: refresh)
            }
        }
    }
}

struct RowStatus: View {
    let row: PendingDecisionSummary

    var body: some View {
        if row.updated {
            Text("Updated \(row.updatedAt.date.formatted())")
        }
        if row.status != .open, row.status != .reference {
            Label(row.status.rawValue, systemImage: icon)
        }
        if row.muted {
            Label("Muted", systemImage: "bell.slash")
        }
        if row.snoozed {
            Label("Snoozed", systemImage: "moon")
        }
    }

    private var icon: String {
        if row.status.needsRefresh || row.section == .toAnswer {
            return "exclamationmark.triangle"
        }
        if row.section == .waiting {
            return "clock"
        }
        return row.status == .received ? "checkmark.circle" : "archivebox"
    }
}

struct RevisionNotice: View {
    let request: DecisionRequest
    let review: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label("This request changed", systemImage: "arrow.triangle.2.circlepath")
                Text(request.presentation.question).font(.title2.bold())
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
