import MeatboxCore
import SwiftUI

struct PermissionHeroCard: View {
    let review: PermissionReviewModel
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: review.heroAmount)
                .font(.largeTitle.weight(.semibold)).monospacedDigit()
            Text(verbatim: review.summary).font(Appearance.body).foregroundStyle(palette.detail)
        }
        .fixedSize(horizontal: false, vertical: true)
        .insetOptionSurface()
        .accessibilityElement(children: .combine)
    }
}

struct PermissionTermsGroup: View {
    let rows: [PermissionReviewModel.Row]
    @Environment(\.palette) private var palette
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let stacked = size.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) :
            AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 16))
        VStack(spacing: 0) {
            ForEach(rows.indices, id: \.self) { index in
                if index > 0 {
                    ReaderDivider()
                }
                let row = rows[index]
                layout {
                    Text(verbatim: row.label).font(Appearance.effect)
                        .foregroundStyle(palette.detail).layoutPriority(1)
                    Text(verbatim: row.value).font(Appearance.body).monospacedDigit()
                        .multilineTextAlignment(stacked ? .leading : .trailing)
                        .frame(maxWidth: .infinity, alignment: stacked ? .leading : .trailing)
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 9)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 16).optionSurface()
    }
}

struct VerificationDetailsDisclosure: View {
    let review: PermissionReviewModel
    @Environment(\.palette) private var palette

    var body: some View {
        DisclosureGroup("Verification details") {
            ForEach(review.verificationDetails, id: \.label) { row in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: row.label).font(Appearance.metadata)
                    Text(verbatim: row.value).font(Appearance.metadata.monospaced())
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 8)
                .accessibilityElement(children: .combine)
            }
        }
        .fullRowDisclosure()
        .font(Appearance.section).foregroundStyle(palette.detail)
        .padding(.horizontal, 16).padding(.vertical, 12).optionSurface()
    }
}

struct PermissionActions: View {
    let secondary: String
    let role: ButtonRole
    let cancel: () -> Void
    let primary: String
    let proceed: () -> Void
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12)) :
            AnyLayout(HStackLayout(spacing: 12))
        layout {
            Button(secondary, role: role, action: cancel)
                .buttonStyle(ReaderButton(tinted: true)).optionSurface()
            Button(action: proceed) {
                Text(verbatim: primary).frame(maxWidth: .infinity)
            }
            .buttonStyle(ReaderButton(primary: true))
        }
    }
}
