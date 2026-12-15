import MeatboxCore
import SwiftUI

struct MacActionBar: View {
    let editor: MacEditor
    @Binding var asking: Bool
    private var request: DecisionRequest {
        editor.request
    }

    private var workspace: MacWorkspace {
        editor.surface.workspace
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if editor.store.failure != nil {
                SyncBanner(store: editor.store) {
                    Task { await workspace.refreshManually() }
                } repair: { workspace.coordinator?.panel.visit(.pairing) }
            }
            HStack {
                if showUpdateHint {
                    Text(ReplyStrings.unchanged(request)).font(.footnote)
                        .foregroundStyle(Appearance.detail)
                } else if editor.visual, editor.writable, !editor.review.correcting, answer == nil {
                    Text("Select an option").font(Appearance.metadata)
                        .foregroundStyle(Appearance.detail)
                }
                Spacer()
                if editor.review.correcting {
                    Button("Cancel") { editor.review.cancelCorrection() }
                        .buttonStyle(.bordered).controlSize(.large)
                }
                if editor.supported, editor.ownsLease, !editor.pending {
                    decisionButtons
                }
            }
        }
        .padding(.horizontal, request.wide ? Appearance.wideInset : Appearance.inset)
        .padding(.vertical, 8)
        .sheet(isPresented: $asking) { AskBackView(editor: editor) }
    }

    @ViewBuilder private var decisionButtons: some View {
        if editor.writable {
            if !editor.review.correcting {
                Button("Ask back") { asking = true }.buttonStyle(ReaderButton())
            }
            if !editor.embedsSubmission || editor.visual {
                sendButton
            }
        }
    }

    private var showUpdateHint: Bool {
        editor.review.correcting && (!editor.embedsSubmission || editor.visual) &&
            !request.changesAnswer(answer)
    }

    private var answer: AnswerPayload? {
        let document = editor.review.document
        return editor.visual ? editor.review.primary :
            try? editor.review.selections.answer(for: request, draft: document)
    }

    private var sendButton: some View {
        let answer = answer
        let selected = answer?.choiceId ?? editor.review.document.selectedChoiceId
        let presenter = DecisionActionPresenter(request, choice: selected)
        let title = selected == nil ? "Send" : "Send · \(presenter.primary)"
        let stale = !request.changesAnswer(answer) || editor.review.replaced != nil
        return Button(editor.review.correcting ? request.updateTitle(answer) : title) {
            editor.send()
        }
        .buttonStyle(ReaderButton(primary: true))
        .disabled((editor.visual ? answer == nil : !ready) || (editor.review.correcting && stale))
        .help("Send answer (⌘↩)")
    }

    private var ready: Bool {
        let draft = editor.review.document
        switch request.interaction {
        case .choice:
            return draft.selectedChoiceId != nil ||
                !editor.review.selections.custom.trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
        case .response:
            return draft.generalNote?.trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty == false
        default: return true
        }
    }
}

struct MacRequestMenu: View {
    let surface: MacSurface
    let request: DecisionRequest

    var body: some View {
        let workspace = surface.workspace
        Menu("More", systemImage: "ellipsis.circle") {
            Button("Refresh") { Task { await workspace.refreshManually() } }
            RequestLinks(request: request)
            let active = workspace.activeEditor(for: request, surface: surface)
            if let editor = active, editor.supported, editor.ownsLease {
                let project = request.identity.projectId
                Divider()
                if request.revision.state == .open {
                    if (editor.store.cache.snoozed[editor.id] ?? .distantPast) > .now {
                        Button("End Snooze") { editor.perform { try await $0.snooze(
                            editor.id,
                            until: nil
                        ) } }
                    } else {
                        Button("Snooze for One Hour") {
                            editor.perform { try await $0.snooze(
                                editor.id,
                                until: .now.addingTimeInterval(3600)
                            ) }
                        }
                    }
                }
                let muted = editor.store.cache.muted.contains(project)
                Button(muted ? "Unmute Project" : "Mute Project") {
                    editor.perform { try await $0.mute(project, muted: !muted) }
                }
            }
        }
        .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden)
        .foregroundStyle(.secondary).tint(.secondary).fixedSize().help("More")
    }
}

private struct AskBackView: View {
    let editor: MacEditor
    @Environment(\.dismiss) private var dismiss
    @State private var anchors: Set<AttachmentId> = []

    var body: some View {
        let text = editor.field(\.askBackDraft).text
        VStack(alignment: .leading, spacing: 16) {
            Text("Ask back").font(Appearance.question)
            TextField("Question", text: text, axis: .vertical).lineLimit(3...)
            if !editor.request.blinded, !editor.request.evidence.attachments.isEmpty {
                Text("Share with question").font(.headline)
                ScrollView {
                    ForEach(editor.request.evidence.attachments, id: \.id) { item in
                        Toggle(item.label ?? item.accessibleDescription,
                               isOn: $anchors.contains(item.id))
                    }
                }
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Send Question") {
                    let message = AskBackComposerModel(
                        text: text.wrappedValue,
                        anchors: Array(anchors)
                    )
                    editor.perform { try await $0.askBack(message, for: editor.request) }
                    dismiss()
                }.disabled(!editor.writable || text.wrappedValue.trimmingCharacters(
                    in: .whitespacesAndNewlines
                ).isEmpty)
            }
        }.padding(Appearance.inset).frame(width: 390)
    }
}

extension Binding {
    func contains<T: Hashable & Sendable>(_ key: T) -> Binding<Bool> where Value == Set<T> {
        Binding<Bool>(get: { wrappedValue.contains(key) }, set: { active in
            if active {
                wrappedValue.insert(key)
            } else {
                wrappedValue.remove(key)
            }
        })
    }
}
