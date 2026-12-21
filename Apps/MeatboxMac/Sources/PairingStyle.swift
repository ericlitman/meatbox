import MeatboxCore
import SwiftUI

extension PairingForm {
    func details(_ offer: PairingOffer) -> some View {
        let rows = [
            ("Server", offer.publicUrl.serverAddress),
            ("Access", "Full inbox"),
            ("This device", device),
            ("Link expires", offer.expiresAt.date.inboxTimestamp),
        ]
        return VStack(spacing: 0) {
            ForEach(rows, id: \.0) { label, value in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(label).layoutPriority(1)
                    Spacer(minLength: 0)
                    Text(value).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                        .monospacedDigit()
                }
                .padding(.vertical, 10)
                ReaderDivider()
            }
            DisclosureGroup("Server key") {
                Text(offer.publicKeyEd25519).font(.footnote.monospaced())
                    .textSelection(.enabled).padding(.top, 8)
            }
            .fullRowDisclosure()
            .foregroundStyle(.primary).padding(.vertical, 8)
        }
        .pairingGroup()
    }
}

extension View {
    func pairingGroup() -> some View {
        padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Appearance.well, in: .rect(cornerRadius: 12, style: .continuous))
    }
}

struct PairingField: ViewModifier {
    @Environment(\.palette) private var palette
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        content
            .textFieldStyle(.plain)
            .focused($focused)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .frame(minHeight: Appearance.target)
            .background(palette.well, in: shape)
            .overlay {
                shape.strokeBorder(focused ? Color.meatbox : palette.metadata,
                                   lineWidth: focused || contrast == .increased ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onTapGesture { focused = true }
    }
}
