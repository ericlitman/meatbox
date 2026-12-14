import MeatboxCore
import SwiftUI

struct MacActionBar: View {
    let editor: MacEditor
    @State private var asking = false
    @State private var authorizing = false
    private var request: DecisionRequest {
        editor.request
    }

    private var project: ProjectId {
        request.identity.projectId
    }

    private var workspace: MacWorkspace {
        editor.surface.workspace
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if editor.store.freshness != .live {
                Label(workspace.connection, systemImage: "wifi.slash").font(.caption)
            }
            HStack {
                Menu("Actions", systemImage: "ellipsis.circle") {
                    actions
                }.menuStyle(.borderlessButton).fixedSize().labelStyle(.iconOnly)
                Spacer()
                if editor.supported, editor.ownsLease, !editor.pending {
                    decisionButtons
                }
            }
        }
        .padding(12)
        .sheet(isPresented: $asking) { AskBackView(editor: editor) }
        .sheet(isPresented: $authorizing) {
            if case let .permission(spec) = request.interaction {
                authorization(spec)
            }
        }
    }

    @ViewBuilder private var actions: some View {
        Button("Refresh") { Task { await workspace.refreshManually() } }
        Button("Copy Link") {
            do {
                let url = try InboxActionController.copyLink(for: request)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
            } catch { editor.review.problem = error.localizedDescription }
        }
        if let url = InboxActionController.openSource(for: request) {
            Button("Open Source") { NSWorkspace.shared.open(url) }
        }
        if editor.supported, editor.ownsLease {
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

    @ViewBuilder private var decisionButtons: some View {
        if editor.writable {
            if editor.review.correcting {
                Button("Cancel") { editor.review.cancelCorrection() }
            } else {
                Button("Ask Back") { asking = true }
            }
            if case .permission = request.interaction {
                Button("Decline") { confirm(false) }.disabled(!live)
                Button("Review…") { authorizing = true }.disabled(!live)
            } else {
                let title = DecisionActionPresenter(
                    request,
                    choice: editor.review.document.selectedChoiceId
                )
                Button(editor.review.correcting ? "Send Correction" : title.primary) {
                    editor.send()
                }
                .buttonStyle(.borderedProminent)
                .fixedSize(horizontal: false, vertical: true)
                .disabled(!ready)
                .help("Send answer (⌘↩)")
            }
        } else if correctable {
            Button("Correct") {
                do {
                    try editor.review.correct()
                } catch { editor.review.problem = error.localizedDescription }
            }
        }
    }

    private var correctable: Bool {
        request.revision.state == .answered && !editor.expired && !editor.review.busy
            && InteractionKind(request.interaction) != .permission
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

    private var live: Bool {
        editor.store.freshness == .live && editor.store.cache.journal.isEmpty && editor.writable
    }

    private func confirm(_ approve: Bool) {
        guard live else { return }
        authorizing = false
        editor.perform { try await $0.confirmPermission(for: request, approveOnce: approve) }
    }

    private func authorization(_ spec: PermissionSpec) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Authorize once").font(.title2.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    MacPermissionTerms(spec: spec)
                    if let expiry = request.revision.expiresAt {
                        Text("Expires \(expiry.local)")
                    }
                }
            }
            HStack {
                Button("Cancel") { authorizing = false }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Authorize \(spec.vendor) up to \(spec.totalCap.display)") {
                    confirm(true)
                }.disabled(!live)
            }
        }.padding(24).frame(width: 480, height: 520)
    }
}

private struct AskBackView: View {
    let editor: MacEditor
    @Environment(\.dismiss) private var dismiss
    @State private var anchors: Set<AttachmentId> = []

    var body: some View {
        let text = editor.field(\.askBackDraft).text
        VStack(alignment: .leading, spacing: 14) {
            Text("Ask Back").font(.title2.bold())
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
        }.padding(22).frame(width: 390)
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
