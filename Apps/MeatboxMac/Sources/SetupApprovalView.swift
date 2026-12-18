import MeatboxCore
import SwiftUI

struct SetupApprovalView: View {
    @Bindable var session: SetupSession
    @Environment(\.colorScheme) private var scheme
    @Environment(\.palette) private var palette

    private var spinner: some View {
        ProgressView().controlSize(.small).colorScheme(scheme).tint(palette.detail)
            .brightness(scheme == .dark ? 0.25 : -0.25)
    }

    var body: some View {
        if session.step == .t3Approval {
            Text("Approve access on this Mac").font(Appearance.subject)
            Text("Paste the code in T3 Code and allow full access to install Meatbox.")
                .foregroundStyle(palette.detail)
            if session.busy {
                HStack {
                    spinner
                    Button("Cancel", action: session.cancel).buttonStyle(ReaderButton(link: true))
                }
            } else {
                HStack {
                    Button("Use a code from T3 Code") { session.authorize(copyCode: false) }
                        .buttonStyle(ReaderButton.quiet)
                    Spacer()
                    Button("Copy code and open T3") { session.authorize(copyCode: true) }
                        .buttonStyle(ReaderButton(primary: true))
                }
            }
        } else if let offer = session.offer {
            Text("Connect to \(offer.accountDisplayName)?").font(Appearance.subject)
            Text(offer.publicUrl.serverAddress).foregroundStyle(palette.detail)
            Toggle("Decision notifications", isOn: $session.notifications).toggleStyle(.checkbox)
            Button("Connect", action: session.join)
                .buttonStyle(ReaderButton(primary: true)).disabled(session.busy)
        } else if let code = session.code {
            Text("Approve on \(session.approving)").font(Appearance.subject)
            Text("Check that the code on the other device matches this one.")
                .foregroundStyle(palette.detail)
            Text(code).font(.title.monospaced()).frame(maxWidth: .infinity)
            HStack {
                spinner
                Text("Waiting for approval…").font(Appearance.metadata)
                Spacer()
                Button("Cancel", action: session.back).buttonStyle(ReaderButton())
            }
        } else if session.busy {
            ProgressView("Requesting approval…")
        }
    }
}
