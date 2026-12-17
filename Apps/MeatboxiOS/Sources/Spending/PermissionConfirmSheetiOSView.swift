import MeatboxCore
import SwiftUI

struct PermissionConfirmSheetiOSView: View {
    let review: PermissionReviewModel
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("One-time spending authorization").font(Appearance.question)
                PermissionHeroCard(review: review)
                PermissionTermsGroup(rows: review.rows)
                VerificationDetailsDisclosure(review: review)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Appearance.inset).font(Appearance.body)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                ReaderDivider()
                PermissionActions(secondary: "Cancel", role: .cancel, cancel: { dismiss() },
                                  primary: "Authorize up to \(review.heroAmount)", proceed: confirm)
                    .padding(.horizontal, Appearance.inset).padding(.vertical, 12)
            }
            .background(Color(uiColor: .systemBackground))
        }
        .presentationDragIndicator(.visible)
        .onKeyPress(.return) { .handled }
    }
}
