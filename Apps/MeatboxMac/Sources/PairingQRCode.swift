import CoreImage.CIFilterBuiltins
import MeatboxCore
import SwiftUI

struct PairingQRCode: View {
    private struct OfferKey: Equatable {
        let account: AccountId?
        let generation: Int
    }

    let transport: HTTPInboxTransport
    @Environment(\.dismiss) private var dismiss
    @State private var image: CGImage?
    @State private var offer: CreatedPairingOffer?
    @State private var problem: PairingProblem?
    @State private var generation = 0

    var body: some View {
        VStack(spacing: 16) {
            Text("Add Device").font(.title2.bold())
            if let image, let offer {
                Image(decorative: image, scale: 1)
                    .interpolation(.none).resizable().scaledToFit()
                    .frame(maxWidth: 260, maxHeight: 260)
                    .padding(20).background(.white)
                    .accessibilityLabel("Pairing QR code")
                Text(PairRequestCode.display(offer.shortCode)).font(.title.monospaced())
                Text("Expires \(offer.expiresAt.date, style: .time)")
                HStack {
                    Button("Copy Link") {
                        #if os(macOS)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(offer.pairingUri.absoluteString,
                                                           forType: .string)
                        #else
                            UIPasteboard.general.string = offer.pairingUri.absoluteString
                        #endif
                    }
                    ShareLink(item: offer.pairingUri)
                }
            } else if let problem {
                Text(problem.message)
            } else {
                ProgressView()
            }
            HStack {
                Button("New Code") { generation += 1 }.disabled(offer == nil && problem == nil)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        #if os(macOS)
            .frame(width: 420)
        #endif
            .task(id: OfferKey(account: transport.accountId, generation: generation)) {
                await generate()
            }
    }

    private func generate() async {
        problem = nil
        offer = nil
        image = nil
        do {
            let issued = try await transport.createPairingOffer()
            try Task.checkCancellation()
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(issued.pairingUri.absoluteString.utf8)
            guard let output = filter.outputImage,
                  let code = CIContext().createCGImage(output, from: output.extent)
            else { throw PairingProblem.invalid }
            offer = issued
            image = code
            try await Task.sleep(for: .seconds(max(0, issued.expiresAt.date.timeIntervalSinceNow)))
            offer = nil
            image = nil
            problem = .expired
        } catch where !Task.isCancelled {
            problem = PairingProblem.failure(error, exchanging: false)
        } catch {}
    }
}
