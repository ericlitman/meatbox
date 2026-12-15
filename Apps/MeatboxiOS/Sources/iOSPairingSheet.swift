import MeatboxCore
import SwiftUI

struct IOSPairingSheet: View {
    @Bindable var app: IOSAppCoordinator

    var body: some View {
        PairingForm(link: $app.pairingLink, server: app.accounts.first?.endpoint,
                    localAvailable: false, device: UIDevice.current.name,
                    cancel: app.accountId == nil ? nil : { app.cancelPairing() },
                    verify: app.verify, join: app.join, finish: app.finishPairing,
                    openInbox: { app.pairing = false },
                    delivering: { app.notifications?.state.delivering == true })
            .toolbar {
                if app.accountId == nil, !app.accounts.isEmpty, !app.joining {
                    Button("Settings", systemImage: "gearshape") { app.settings = true }
                }
            }
    }
}
