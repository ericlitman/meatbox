import MeatboxCore
import SwiftUI

struct IOSReaderDestination: View {
    let app: IOSAppCoordinator
    let store: InboxStore
    let request: DecisionRequest
    @Binding var changed: RequestId?
    @State private var editing: EventId?
    @State private var now = Date()

    var body: some View {
        let detail = RequestDetailPresentation(request, cache: store.cache, now: now)
        let id = request.identity.requestId
        let correcting = Binding(get: {
            store.cache.keepsCorrection(of: id, from: editing)
        }, set: { editing = $0 ? detail.record?.eventId : nil })
        Group {
            if changed == request.identity.requestId, detail.status.editable {
                RevisionNotice(request: request) { changed = nil }
            } else if detail.status.editable || correcting.wrappedValue {
                IOSRequestReaderView(store: store, request: request, files: app.attachments,
                                     transport: app.sessions.transport, correcting: correcting)
                    .id(editing == nil)
            } else {
                IOSReceiptView(app: app, store: store, request: request) {
                    correcting.wrappedValue = true
                }
                .id(detail.record?.eventId)
                .id(request.revision.state)
                .onAppear { editing = nil }
            }
        }
        .onChange(of: detail.record?.eventId) { _, current in
            if editing != nil, detail.conflict != nil {
                editing = current
            }
        }
        .task(id: request.revision.expiresAt) {
            now = Date()
            guard let date = request.revision.expiresAt?.date, date > now else { return }
            try? await Task.sleep(for: .seconds(date.timeIntervalSinceNow))
            if !Task.isCancelled {
                now = Date()
            }
        }
    }
}

struct IOSReceiptView: View {
    let app: IOSAppCoordinator
    let store: InboxStore
    let request: DecisionRequest
    let change: () -> Void

    var body: some View {
        ReceiptContent(request: request, store: store, transport: app.sessions.transport,
                       files: app.attachments, conversation: ConversationLink(request: request),
                       change: change, replace: { app.path.append($0) },
                       evidence: { original, item in
                           if item.webBrief != nil, let files = app.attachments {
                               IOSBriefEvidence(
                                   request: original,
                                   item: item,
                                   files: files,
                                   askBack: nil
                               )
                               .containerRelativeFrame(.vertical)
                           } else {
                               Text(item.label ?? item.accessibleDescription).font(.headline)
                               IOSAttachmentView(attachment: item, files: app.attachments,
                                                 label: item.accessibleDescription)
                           }
                       })
                       .navigationBarTitleDisplayMode(.inline)
                       .refreshable { await app.refresh() }
    }
}
