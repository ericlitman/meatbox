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
                       files: workspace.media, conversation: surface.conversation(request),
                       change: change,
                       replace: { workspace.coordinator?.panel.visit(.review($0)) },
                       evidence: { original, item in
                           if item.webBrief != nil, let media = workspace.media {
                               MacBriefEvidence(request: original, item: item, media: media)
                                   .containerRelativeFrame(.vertical)
                           } else {
                               MacEvidenceView(item: item, workspace: workspace)
                           }
                       }, measure: { height in
                           surface.measure(height + 52, for: .review(request.identity.requestId))
                       })
    }
}

extension MacSurface {
    func conversation(_ request: DecisionRequest) -> ConversationLink {
        ConversationLink(request: request, prepare: save) {
            guard self.selection == request.identity.requestId else { return }
            self.workspace.coordinator?.panel.dismiss()
        }
    }
}
