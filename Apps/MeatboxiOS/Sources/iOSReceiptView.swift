import MeatboxCore
import SwiftUI

struct IOSReaderDestination: View {
    let app: IOSAppCoordinator
    let store: InboxStore
    let request: DecisionRequest
    @Binding var changed: RequestId?
    @State private var editing: EventId?
    @State private var seed = 0
    @State private var now = Date()

    var body: some View {
        let detail = RequestDetailPresentation(request, cache: store.cache, now: now)
        let id = request.identity.requestId
        let correcting = Binding(get: {
            store.cache.keepsCorrection(of: id, from: editing)
        }, set: { editing = $0 ? detail.record?.eventId : nil })
        let draft = request.revision.state == .open ? store.draftNotice(for: id) : nil
        let account = app.accounts.first { $0.id == app.accountId }
        let launches = !app.interactiveDemo && !app.isUsingCloudTransport
        let conversation = ConversationLink(
            request: request, server: account?.endpoint.serverHost ?? "the server",
            launch: !launches ? nil : {
                let url = try await store.ensureConversation(for: id)
                guard app.inbox === store, app.path.last == id else { throw CancellationError() }
                return url
            }
        )
        VStack(spacing: 0) {
            ProjectLine(request: request, draft: draft, conversation: conversation)
            ReaderDivider()
            if changed == id, detail.status.editable {
                RevisionNotice(request: request) { changed = nil }
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Menu {
                                RequestLinks(request: request)
                            } label: {
                                Label("Request actions", systemImage: "ellipsis.circle")
                            }.tint(.primary)
                        }
                    }
            } else if detail.status.editable || correcting.wrappedValue {
                IOSRequestReaderView(store: store, request: request, files: app.attachments,
                                     transport: app.sessions?.transport,
                                     allowLiveActivity: !app.interactiveDemo,
                                     correcting: correcting, base: editing,
                                     retarget: retarget, advance: advance)
                    .id(editing == nil)
                    .id(seed)
            } else {
                IOSReceiptView(app: app, store: store, request: request) {
                    correcting.wrappedValue = true
                }
                .id(detail.record?.eventId)
                .id(request.revision.state)
                .id(request.revision.revision)
                .onAppear { editing = nil }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task(id: request.revision.expiresAt) {
            now = Date()
            guard let date = request.revision.expiresAt?.date, date > now else { return }
            try? await Task.sleep(for: .seconds(date.timeIntervalSinceNow))
            if !Task.isCancelled {
                now = Date()
            }
        }
    }

    private func retarget(_ restart: Bool) {
        editing = store.cache.requests[request.identity.requestId]?.recordedAnswer?.eventId
        if restart {
            seed += 1
        }
    }

    private func advance(_ destination: AnswerDestination) {
        guard app.inbox === store else { return }
        SoundFeedback.playSubmit(enabled: app.notifications?.state.soundsEnabled ?? true)
        guard app.path.last == request.identity.requestId else { return }
        changed = nil
        switch destination {
        case let .request(next): app.path = [next]
        case .inbox: app.path = []
        case .receipt: break
        }
    }
}

struct IOSReceiptView: View {
    let app: IOSAppCoordinator
    let store: InboxStore
    let request: DecisionRequest
    let change: () -> Void
    @State private var snoozing = false
    @State private var failed = false

    private var snoozable: Bool {
        request.revision.state == .reference
            && ContractCompatibility.checkWriteSupport(request).isEmpty
    }

    var body: some View {
        ReceiptContent(request: request, store: store, transport: app.sessions?.transport,
                       files: app.attachments,
                       change: change, replace: { app.path.append($0) },
                       evidence: { original, item in
                           IOSAttachmentView(request: original, attachment: item,
                                             files: app.attachments,
                                             label: item.visibleLabel(blind: original.blinded))
                       })
                       .toolbar {
                           ToolbarItem(placement: .topBarTrailing) { actionsMenu }
                       }
                       .refreshable { await app.refresh() }
                       .sheet(isPresented: $snoozing) {
                           IOSSnoozeSheet(presented: $snoozing) { snooze(until: $0) }
                       }
                       .alert("Couldn’t snooze", isPresented: $failed) {}
    }

    private var actionsMenu: some View {
        let id = request.identity.requestId
        return Menu {
            RequestLinks(request: request)
            if snoozable {
                Divider()
                if (store.cache.snoozed[id] ?? .distantPast) > Date() {
                    Button("End snooze") { snooze(until: nil) }
                } else {
                    Button("Snooze", systemImage: "clock") { snoozing = true }
                }
            }
        } label: {
            Label("Request actions", systemImage: "ellipsis.circle")
        }
        .tint(.primary)
    }

    private func snooze(until: Date?) {
        let id = request.identity.requestId
        Task {
            do {
                try await store.perform { try await $0.snooze(id, until: until) }
            } catch {
                failed = true
            }
        }
    }
}

struct IOSSnoozeSheet: View {
    @Binding var presented: Bool
    let snooze: (Date) -> Void
    @State private var until = Date()

    var body: some View {
        NavigationStack {
            Form {
                DatePicker("Until", selection: $until, in: Date()...)
                Button("Snooze") {
                    snooze(until)
                    presented = false
                }
                .disabled(until <= Date())
            }
            .navigationTitle("Snooze")
            .toolbar { Button("Cancel") { presented = false } }
        }
    }
}
