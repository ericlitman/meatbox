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

    var body: some View {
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
            .task(id: lastRefresh) { await load() }
        }
        if let problem {
            Text(problem)
        }
    }

    private func saved() async throws -> Bool? {
        try await transport.config()?.config.showRealAfterPreviews
    }

    private func load() async {
        unavailable = false
        let loaded = try? await saved()
        guard !Task.isCancelled else { return }
        value = loaded
        unavailable = loaded == nil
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
                guard let actual = try? await saved() else { return }
                value = actual
                if actual == next {
                    problem = nil
                }
            }
        }
    }
}
