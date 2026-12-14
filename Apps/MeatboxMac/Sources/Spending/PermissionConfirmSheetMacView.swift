import MeatboxCore
import SwiftUI

struct PermissionConfirmSheetMacView: View {
    let review: PermissionReviewModel
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("One-time spending authorization").font(.title2.bold())
                ForEach(review.terms.indices, id: \.self) { index in
                    Text(verbatim: review.terms[index])
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(action: confirm) {
                    Text(verbatim: review.authorization)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("Cancel", role: .cancel) { dismiss() }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .frame(minWidth: 360, idealWidth: 500, minHeight: 380, idealHeight: 600)
        .onKeyPress(.return) { .handled }
    }
}
