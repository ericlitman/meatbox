import MeatboxCore
import SwiftUI

struct MacPairingView: View {
    @Bindable var workspace: MacWorkspace
    let surface: MacSurface

    var body: some View {
        PairingForm(link: $workspace.pairingLink, server: workspace.current?.endpoint,
                    localAvailable: workspace.health != nil, device: "Meatbox for Mac",
                    servers: workspace.discoveredServers.filter { server in
                        !workspace.accounts.contains { $0.id == server.account.id }
                    },
                    requestApproval: { account, display in
                        try await workspace.requestApproval(account, display: display)
                    },
                    cancel: nil,
                    verify: workspace.verify, join: { link, offer, device, enabled in
                        try await workspace.join(link, offer: offer, device: device,
                                                 notifications: enabled)
                    }, finish: workspace.finishPairing,
                    delivering: { workspace.notifications?.state.delivering == true })
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                surface.measurePairing(height)
            }
    }
}
