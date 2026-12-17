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
                    requestApproval: workspace.requestApproval,
                    cancel: nil,
                    verify: workspace.verify, join: workspace.join, finish: workspace.finishPairing,
                    delivering: { workspace.notifications?.state.delivering == true })
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                surface.measurePairing(height)
            }
    }
}
