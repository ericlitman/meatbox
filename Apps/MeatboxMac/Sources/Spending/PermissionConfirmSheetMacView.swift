import MeatboxCore
import SwiftUI

struct PermissionConfirmSheetMacView: View {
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
                PermissionActions(secondary: "Cancel", role: .cancel, cancel: { dismiss() },
                                  primary: "Authorize \(review.heroAmount)", proceed: confirm)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Appearance.inset).font(Appearance.body)
        }
        .frame(minWidth: 360, idealWidth: 500, minHeight: 380, idealHeight: 600)
        .onKeyPress(.return) { .handled }
    }
}
