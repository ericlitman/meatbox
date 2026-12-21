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
        } else if session.step == .deviceApproval {
            Text("Approve on \(session.approving?.name ?? "")").font(Appearance.subject)
            Text("Approve this Mac in Meatbox on a paired device if the codes match.")
                .foregroundStyle(palette.detail)
            if let code = session.code {
                Text(code).font(.title.monospaced()).frame(maxWidth: .infinity)
                HStack {
                    spinner
                    Text("Waiting for approval…").font(Appearance.metadata)
                }
            } else if session.busy {
                HStack {
                    spinner
                    Text("Requesting approval…").font(Appearance.metadata)
                }
            }
            HStack {
                if let account = session.approving {
                    Button("Use a pairing code instead") { session.useCode(account) }
                        .buttonStyle(ReaderButton.quiet)
                }
                Spacer()
                Button("Cancel", action: session.back).buttonStyle(ReaderButton())
            }
        }
    }
}
