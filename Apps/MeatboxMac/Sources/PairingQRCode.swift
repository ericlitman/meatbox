import CoreImage.CIFilterBuiltins
import MeatboxCore
import SwiftUI

struct PairingQRCode: View {
    let workspace: MacWorkspace
    @Environment(\.dismiss) private var dismiss
    @State private var image: CGImage?
    @State private var offer: PairingOffer?
    @State private var problem: PairingProblem?
    @State private var attempt: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 16) {
            Text("Pair another device").font(.title2.bold())
            Text("Each device needs a fresh, unused link.")
            if let image, let offer {
                Text(offer.publicUrl.absoluteString)
                Text("Expires \(offer.expiresAt.date.formatted())")
                Image(decorative: image, scale: 1)
                    .interpolation(.none).resizable().scaledToFit()
                    .frame(width: 260, height: 260)
                    .padding(20).background(.white)
                    .accessibilityLabel("Pairing QR code")
            } else {
                Button(attempt == nil ? "Paste pairing link" : "Checking link…") { inspect() }
                    .disabled(attempt != nil)
            }
            if let problem {
                Text(problem.message)
            }
            Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(24).frame(width: 420)
        .onDisappear { clear() }
        .onChange(of: workspace.current?.id) { clear(); dismiss() }
        .task(id: offer?.offerId) {
            guard let offer else { return }
            try? await Task.sleep(for: .seconds(max(0, offer.expiresAt.date.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            clear()
            problem = .expired
        }
    }

    private func clear() {
        attempt?.cancel()
        attempt = nil
        image = nil
        offer = nil
    }

    private func inspect() {
        problem = nil
        let text = NSPasteboard.general.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        attempt = Task {
            defer { attempt = nil }
            do {
                let invitation = try PairingInvitation(text)
                let offer = try await invitation.inspect()
                try await workspace.verify(offer)
                try Task.checkCancellation()
                let filter = CIFilter.qrCodeGenerator()
                filter.message = Data(text.utf8)
                guard let output = filter.outputImage,
                      let code = CIContext().createCGImage(output, from: output.extent)
                else { throw PairingProblem.invalid }
                self.offer = offer
                image = code
            } catch {
                if !Task.isCancelled {
                    problem = PairingProblem.failure(error, exchanging: false)
                }
            }
        }
    }
}
