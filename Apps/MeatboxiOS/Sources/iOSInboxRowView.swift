import MeatboxCore
import SwiftUI

struct IOSInboxRowView: View {
    let row: PendingDecisionSummary
    let request: DecisionRequest?
    let files: AttachmentStore?
    let refreshes: Int
    @Environment(\.dynamicTypeSize) private var size
    let open: () -> Void
    var body: some View {
        let offset = size.isAccessibilitySize ? 0 : Appearance.mark + 12
        Button(action: open) {
            InboxRowContent(row: row, request: request, files: files, refreshes: refreshes)
        }
        .buttonStyle(ReaderButton(row: true))
        .listRowInsets(EdgeInsets())
        .alignmentGuide(.listRowSeparatorLeading) { _ in
            Appearance.inset + offset
        }
    }
}
