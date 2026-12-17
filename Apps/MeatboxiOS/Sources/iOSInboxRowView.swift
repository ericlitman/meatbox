import MeatboxCore
import SwiftUI

struct IOSInboxRowView: View {
    let row: PendingDecisionSummary
    let request: DecisionRequest?
    let files: AttachmentStore?
    let refreshes: Int
    let summaries: InboxRowSummaries
    let showProject: Bool
    let selected: Bool
    let focused: Bool
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            InboxRowContent(row: row, request: request, files: files, refreshes: refreshes,
                            summaries: summaries, showProject: showProject, focused: focused)
        }
        .buttonStyle(InboxRowButton(selected: selected, focused: focused))
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
    }
}
