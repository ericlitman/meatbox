import CoreImage.CIFilterBuiltins
import MeatboxCore
import SwiftUI

struct PairingQRCode: View {
    private struct OfferKey: Equatable {
        let account: AccountId?
        let generation: Int
    }

    let transport: HTTPInboxTransport?
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var loopback = false
    @State private var image: CGImage?
    @State private var offer: CreatedPairingOffer?
    @State private var problem: PairingProblem?
    @State private var generation = 0
    #if os(macOS)
        @State private var copied: Int?
        private let spacing: CGFloat = 10
    #else
        private let spacing: CGFloat = 16
    #endif

    var body: some View {
        VStack(spacing: spacing) {
            Text("Add Device").font(.title2.bold())
            if let image, let offer {
                Image(decorative: image, scale: 1)
                    .interpolation(.none).resizable().scaledToFit()
                #if os(macOS)
                    .frame(width: 168, height: 168)
                    .padding(10).background(.white, in: .rect(cornerRadius: 10))
                #else
                    .frame(maxWidth: 260, maxHeight: 260)
                    .padding(20).background(.white)
                #endif
                    .accessibilityLabel("Pairing QR code")
                Text(PairRequestCode.display(offer.shortCode)).font(.title.monospaced())
                Text(address).font(.body).textSelection(.enabled)
                if loopback {
                    Text("Use the server’s HTTPS address to pair a phone.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("Expires \(offer.expiresAt.date, style: .time)")
                HStack {
                    Button("Copy Link") {
                        #if os(macOS)
                            guard transport != nil else { return }
                            NSPasteboard.general.clearContents()
                            let board = NSPasteboard.general
                            if board.setString(offer.pairingUri.absoluteString, forType: .string) {
                                copied = board.changeCount
                            }
                        #else
                            UIPasteboard.general.string = offer.pairingUri.absoluteString
                        #endif
                    }
                    #if os(macOS)
                        ShareLink("Share…", item: offer.pairingUri).disabled(transport == nil)
                    #else
                        ShareLink(item: offer.pairingUri)
                    #endif
                }
            } else if let problem {
                Text(problem.message)
            } else {
                ProgressView()
            }
            HStack {
                Button("New Code") { generation += 1 }.disabled(offer == nil && problem == nil)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                #if os(macOS)
                    .buttonStyle(ReaderButton(primary: true))
                #endif
            }
        }
        #if os(macOS)
        .buttonStyle(ReaderButton(height: 36))
        .padding(16)
        .frame(width: 420).onDisappear(perform: clearOffer)
        #else
        .padding(24)
        #endif
        .task(id: OfferKey(account: transport?.accountId, generation: generation)) {
            await generate()
        }
    }

    private func clearOffer() {
        offer = nil
        image = nil
        address = ""
        loopback = false
        #if os(macOS)
            if let copied, NSPasteboard.general.changeCount == copied {
                NSPasteboard.general.clearContents()
            }
            copied = nil
        #endif
    }

    private func generate() async {
        problem = nil
        clearOffer()
        do {
            let issued: CreatedPairingOffer
            if let transport {
                let server = try await transport.sessionInfo().publicUrl
                issued = try await transport.createPairingOffer()
                let link = issued.pairingUri.absoluteString
                guard try PairingInvitation(link).endpoint == server
                else { throw PairingProblem.changed }
                address = server.serverAddress
                loopback = (try? PairingInvitation(link, physicalPhone: true)) == nil
            } else {
                #if os(macOS) && DEBUG
                    guard SetupFixtures.enabled else { return }
                    issued = try SetupFixtures.offer()
                    address = "https://home.example.test:7443"
                #else
                    return
                #endif
            }
            try Task.checkCancellation()
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(issued.pairingUri.absoluteString.utf8)
            guard let output = filter.outputImage,
                  let code = CIContext().createCGImage(output, from: output.extent)
            else { throw PairingProblem.invalid }
            offer = issued
            image = code
            guard transport != nil else { return }
            try await Task.sleep(for: .seconds(max(0, issued.expiresAt.date.timeIntervalSinceNow)))
            try Task.checkCancellation()
            clearOffer()
            problem = .expired
        } catch where !Task.isCancelled {
            problem = PairingProblem.failure(error, exchanging: false)
        } catch {}
    }
}
