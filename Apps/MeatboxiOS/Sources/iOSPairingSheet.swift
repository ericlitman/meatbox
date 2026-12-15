import MeatboxCore
import SwiftUI

struct IOSPairingSheet: View {
    @Bindable var app: IOSAppCoordinator

    var body: some View {
        ScrollView {
            PairingForm(link: $app.pairingLink, server: app.accounts.first?.endpoint,
                        localAvailable: false, device: UIDevice.current.name,
                        cancel: app.accountId == nil ? nil : { app.pairing = false },
                        verify: app.verify, join: app.join, finish: app.finishPairing)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if app.accountId == nil, !app.accounts.isEmpty, !app.joining {
                Button("Settings", systemImage: "gearshape") { app.settings = true }
            }
        }
    }
}
