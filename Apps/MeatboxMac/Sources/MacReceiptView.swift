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
                           if item.webBrief != nil, let media = workspace.media {
                               MacBriefEvidence(request: original, item: item, media: media)
                                   .containerRelativeFrame(.vertical)
                           } else {
                               MacEvidenceView(item: item, workspace: workspace)
                           }
                       })
    }
}

extension MacSurface {
    func conversation(_ request: DecisionRequest) -> ConversationLink {
        ConversationLink(request: request, window: {
            guard self.selection == request.identity.requestId else { return nil }
            return self.workspace.coordinator?.panel.hostingWindow
        }, prepare: save, opened: {
            guard self.selection == request.identity.requestId else { return }
            self.workspace.coordinator?.panel.dismiss()
        })
    }
}
