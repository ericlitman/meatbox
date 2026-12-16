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

    private var ordinary: Bool {
        !editor.embedsSubmission || editor.visual
    }

    private var talks: Bool {
        ordinary && InboxActionController.openSource(for: request) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if editor.store.failure != nil {
                SyncBanner(store: editor.store) {
                    Task { await workspace.refreshManually() }
                } repair: { workspace.coordinator?.panel.visit(.pairing) }
            }
            if editor.writable, ordinary {
                let enabled = editor.answer != nil && editor.review.replaced == nil
                let hint = enabled ? nil : editor.review.document.sendHint(
                    for: request,
                    correcting: editor.review.correcting
                )
                DecisionButtons(conversation: editor.surface.conversation(request),
                                correcting: editor.review.correcting, enabled: enabled, hint: hint,
                                cancel: editor.review.cancelCorrection, send: editor.send)
            } else if editor.writable {
                HStack {
                    Spacer()
                    if editor.review.correcting {
                        Button("Cancel") { editor.review.cancelCorrection() }
                    } else {
                        Button("Ask back") { asking = true }.buttonStyle(ReaderButton())
                    }
                }
            } else if talks || editor.review.correcting {
                HStack(spacing: 12) {
                    if talks {
                        editor.surface.conversation(request)
                    }
                    Spacer()
                    if editor.review.correcting {
                        Button("Cancel") { editor.review.cancelCorrection() }
                            .buttonStyle(ReaderButton(link: true))
                    }
                }
            }
        }
        .frame(maxWidth: request.wide ? .infinity : 780, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Appearance.inset)
        .padding(.vertical, 8)
        .sheet(isPresented: $asking) { AskBackView(editor: editor) }
    }
}

struct MacRequestMenu: View {
    let surface: MacSurface
    let request: DecisionRequest
    @State private var asking = false

    var body: some View {
        let workspace = surface.workspace
        Menu("More", systemImage: "ellipsis.circle") {
            Button("Refresh") { Task { await workspace.refreshManually() } }
            RequestLinks(request: request)
            let active = workspace.activeEditor(for: request, surface: surface)
            if let editor = active, editor.supported, editor.ownsLease {
                let ordinary = !editor.embedsSubmission || editor.visual
                if ordinary, editor.writable, !editor.review.correcting {
                    Button("Ask back") { asking = true }
                }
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
        .sheet(isPresented: $asking) {
            if let editor = workspace.activeEditor(for: request, surface: surface) {
                AskBackView(editor: editor)
            }
        }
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
