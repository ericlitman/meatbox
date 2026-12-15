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
                ForEach(review.terms.indices, id: \.self) { index in
                    Text(verbatim: review.terms[index])
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(action: confirm) {
                    Text(verbatim: review.authorization)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(ReaderButton(primary: true))
                Button("Cancel", role: .cancel) { dismiss() }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Appearance.inset).font(Appearance.body)
        }
        .onKeyPress(.return) { .handled }
    }
}
