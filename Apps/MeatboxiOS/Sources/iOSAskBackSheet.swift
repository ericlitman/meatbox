import MeatboxCore
import SwiftUI

struct IOSAskBackSheet: View {
    let draft: ReaderDraft
    let request: DecisionRequest
    @State private var sending = false
    @Environment(\.dismiss) private var dismiss

    private var message: AskBackComposerModel {
        AskBackComposerModel(text: draft.document.askBackDraft ?? "", anchors: draft.anchors)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Question", text: draft.text(\.askBackDraft), axis: .vertical)
                        .lineLimit(4...)
                }
                if !request.blinded, !request.evidence.attachments.isEmpty {
                    Section("Share with question") {
                        ForEach(request.evidence.attachments, id: \.id) { item in
                            Toggle(item.label ?? item.accessibleDescription, isOn: Binding(
                                get: { draft.anchors.contains(item.id) },
                                set: { draft.anchor(item.id, selected: $0) }
                            ))
                        }
                    }
                }
                if let shared = try? message.preview(for: request), !shared.isEmpty {
                    Section("Included") {
                        ForEach(shared, id: \.id) { Text($0.accessibleDescription) }
                    }
                }
                Button("Send question", action: send).disabled(message.text.isBlank)
                if let issue = draft.issue {
                    Text(issue)
                }
            }
            .navigationTitle("Ask Back")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Cancel") { dismiss() } }
            .disabled(sending)
            .interactiveDismissDisabled(sending)
        }
    }

    private func send() {
        guard !sending else { return }
        let question = message
        sending = true
        Task {
            defer { sending = false }
            do {
                try await draft.store.perform { try await $0.askBack(question, for: request) }
            } catch {
                draft.report(error)
                let queued = draft.store.cache.journal.contains {
                    guard case .askBack = $0.operation else { return false }
                    return $0.requestId == request.identity.requestId
                }
                guard queued else { return }
            }
            dismiss()
        }
    }
}
