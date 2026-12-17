import MeatboxCore
import SwiftUI

struct IOSPairingSheet: View {
    @Bindable var app: IOSAppCoordinator

    var body: some View {
        PairingForm(link: $app.pairingLink, server: app.accounts.first?.endpoint,
                    localAvailable: false, device: UIDevice.current.name,
                    servers: app.accounts.isEmpty ? app.discoveredServers : [],
                    requestApproval: app.requestApproval,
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

extension IOSAppCoordinator {
    func monitorApprovals() {
        guard UIApplication.shared.applicationState == .active else { return }
        approval.start(sessions.transport, enrollment: enrollment)
    }

    func browse() async {
        guard demo == nil else { return }
        for await endpoints in ServerDiscovery.bonjour() {
            do { try await discover(endpoints) } catch is CancellationError { return } catch {}
        }
    }
}
