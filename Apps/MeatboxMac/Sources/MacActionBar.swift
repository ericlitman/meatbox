import MeatboxCore
import SwiftUI

struct MacActionBar: View {
    let editor: MacEditor
    var inFlow = false
    private var request: DecisionRequest {
        editor.request
    }

    private var workspace: MacWorkspace {
        editor.surface.workspace
    }

    private var ordinary: Bool {
        !editor.embedsSubmission || editor.visual
    }

    private enum Specialized {
        case permission(PermissionReviewModel)
        case check(BuildCheckSpec, DraftSession)
    }

    private var specialized: Specialized? {
        guard editor.supported else { return nil }
        switch request.interaction {
        case .permission:
            return (try? PermissionReviewModel(request)).map(Specialized.permission)
        case let .buildCheck(spec):
            return editor.review.studySession.map { .check(spec, $0) }
        default:
            return nil
        }
    }

    var hasContent: Bool {
        specialized != nil || editor.store.failure != nil || (editor.writable && ordinary)
            || editor.review.correcting
    }

    @ViewBuilder private var actions: some View {
        switch specialized {
        case let .permission(review):
            let (store, id) = (editor.store, editor.id)
            PermissionReviewMacView(
                context: PermissionContext(review: review,
                                           account: store.engine.drafts.account.accountId,
                                           online: store.freshness == .live && editor.ownsLease,
                                           revoked: false),
                actions: InboxActionController(engine: store.engine),
                refresh: { try await store.refresh() },
                reload: { try await store.reload() },
                prepareAdvance: {
                    let (earlier, earlierUnfiltered) = (
                        store.projection,
                        store.unfilteredProjection
                    )
                    return {
                        try? await store.reload()
                        workspace.coordinator?.panel.advance(
                            store.projection.destination(
                                afterAnswering: id, correcting: false, from: earlier,
                                unfiltered: store.unfilteredProjection,
                                earlierUnfiltered: earlierUnfiltered
                            ),
                            answered: id, in: store
                        )
                    }
                },
                state: editor.review.permission
            )
        case let .check(spec, session):
            let correcting = editor.review.correcting
            BuildActions(
                request: request, spec: spec, session: session, writable: editor.writable,
                correcting: correcting, submit: { editor.submit($0, correcting: correcting) },
                disposition: Bindable(editor.review).disposition
            )
            .disabled(!editor.writable)
        case nil: EmptyView()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if editor.store.failure != nil {
                SyncBanner(store: editor.store) {
                    Task { await workspace.refreshManually() }
                } repair: { workspace.coordinator?.panel.visit(.pairing) }
            }
            actions
            if editor.writable, ordinary {
                let enabled = editor.sendable
                let hint = enabled ? nil : editor.review.document.sendHint(
                    for: request,
                    correcting: editor.review.correcting
                )
                let commandToSend = !editor.surface.returnSends ||
                    InteractionKind(request.interaction) == .response
                DecisionButtons(correcting: editor.review.correcting, enabled: enabled, hint: hint,
                                commandToSend: commandToSend,
                                cancel: editor.review.cancelCorrection, send: editor.send)
            } else if editor.review.correcting {
                HStack {
                    if editor.pending {
                        Label(InboxStatus.correction.rawValue, systemImage: "clock")
                    }
                    Spacer()
                    Button("Cancel") { editor.review.cancelCorrection() }
                        .buttonStyle(ReaderButton(link: true))
                }
            }
        }
        .frame(
            maxWidth: editor.surface.wideReader ? .infinity : 780,
            alignment: .leading
        )
        .frame(maxWidth: .infinity)
        .padding(.horizontal, inFlow ? 0 : Appearance.inset)
        .padding(.vertical, 10)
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
                if editor.writable, !editor.review.correcting {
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
            TextField("Question", text: text, axis: .vertical)
                .returnAddsLine()
                .lineLimit(3...)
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
