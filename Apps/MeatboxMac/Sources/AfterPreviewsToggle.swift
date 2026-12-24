import MeatboxCore
import SwiftUI

struct AfterPreviewsToggle: View {
    let transport: HTTPInboxTransport
    let lastRefresh: Date?
    @State private var value: Bool?
    @State private var saving = false
    @State private var unavailable = false
    @State private var problem: String?
    private let title = "Show real After previews"

    private struct Reload: Equatable {
        let lastRefresh: Date?
        let saving: Bool
    }

    var body: some View {
        ZStack {
            if let value {
                Toggle(title, isOn: Binding(get: { value }, set: { save($0, replacing: value) }))
                    .tint(.meatbox)
                    .disabled(saving)
            } else {
                LabeledContent(title) {
                    if unavailable {
                        Text("Unavailable").foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
            }
        }
        .task(id: Reload(lastRefresh: lastRefresh, saving: saving)) { await load() }
        if let problem {
            Text(problem)
        }
    }

    private func load() async {
        guard !saving else { return }
        unavailable = false
        let loaded = try? await transport.config()?.config.showRealAfterPreviews
        guard !Task.isCancelled, !saving else { return }
        guard let loaded else {
            unavailable = true
            return
        }
        if loaded != value {
            problem = nil
        }
        value = loaded
    }

    private func save(_ next: Bool, replacing previous: Bool) {
        saving = true
        problem = nil
        value = next
        Task {
            defer { saving = false }
            do {
                try await transport.setShowRealAfterPreviews(next)
            } catch {
                value = previous
                problem = "Couldn’t update this account."
            }
        }
    }
}
