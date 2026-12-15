import MeatboxCore
import SwiftUI

struct PairingDetails: View {
    let offer: PairingOffer
    let device: String
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            LabeledContent("Server", value: offer.publicUrl.serverHost)
            ReaderDivider()
            LabeledContent("Access", value: "Full inbox")
            ReaderDivider()
            LabeledContent("This device", value: device)
            ReaderDivider()
            LabeledContent("Link expires", value: offer.expiresAt.date.inboxTimestamp)
                .monospacedDigit()
            ReaderDivider()
            DisclosureGroup("Server key") {
                Text(offer.publicKeyEd25519).font(.footnote.monospaced())
                    .textSelection(.enabled).padding(.top, 8)
            }
            .tint(palette.detail).foregroundStyle(.primary).padding(.vertical, 8)
        }
        .labeledContentStyle(PairingRow())
        .pairingGroup()
    }
}

private struct PairingRow: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            configuration.label.layoutPriority(1)
            Spacer(minLength: 0)
            configuration.content.foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 10)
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
