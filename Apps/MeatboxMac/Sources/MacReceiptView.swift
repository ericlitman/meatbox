import MeatboxCore
import SwiftUI

struct MacReceiptView: View {
    let surface: MacSurface
    let store: InboxStore
    let request: DecisionRequest
    let change: () -> Void

    var body: some View {
        let workspace = surface.workspace
        ReceiptContent(request: request, store: store, transport: workspace.transport,
                       files: workspace.media, change: change,
                       replace: { workspace.coordinator?.panel.visit(.review($0)) },
                       evidence: { original, item in
                           MacEvidenceView(request: original, item: item, workspace: workspace)
                       })
    }
}

extension MacSurface {
    func conversation(_ request: DecisionRequest) -> ConversationLink {
        let launch: (() async throws -> URL)? = if let store = workspace.store, !workspace.preview {
            {
                let id = request.identity.requestId
                guard self.workspace.store === store, self.selection == id else {
                    throw CancellationError()
                }
                let url = try await store.ensureConversation(for: id)
                guard self.workspace.store === store, self.selection == id else {
                    throw CancellationError()
                }
                return url
            }
        } else {
            nil
        }
        return ConversationLink(request: request, server: workspace.serverName, window: {
            guard self.selection == request.identity.requestId else { return nil }
            return self.workspace.coordinator?.panel.hostingWindow
        }, surface: self, prepare: save, opened: {
            guard self.selection == request.identity.requestId else { return }
            self.workspace.coordinator?.panel.dismiss()
        }, launch: launch)
    }
}
