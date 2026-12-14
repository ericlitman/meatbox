import MeatboxCore
import SwiftUI

struct IOSAskBackSheet: View {
    let draft: ReaderDraft
    let request: DecisionRequest
    @State private var anchors: [AttachmentId] = []
    @State private var sending = false
    @Environment(\.dismiss) private var dismiss

    private var message: AskBackComposerModel {
        AskBackComposerModel(text: draft.document.askBackDraft ?? "", anchors: anchors)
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
                                get: { anchors.contains(item.id) },
                                set: { selected in
                                    anchors.removeAll { $0 == item.id }
                                    if selected {
                                        anchors.append(item.id)
                                    }
                                }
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
                if draft.issue != nil {
                    return
                }
            }
            let id = draft.document.requestId
            let cache = draft.store.cache
            if cache.conflicts[id] == nil, !cache.journal.contains(where: { $0.requestId == id }) {
                draft.edit { $0.askBackDraft = nil }
            }
            dismiss()
        }
    }
}
