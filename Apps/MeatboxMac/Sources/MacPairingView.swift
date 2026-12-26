import MeatboxCore
import SwiftUI

struct MacPairingView: View {
    @Bindable var workspace: MacWorkspace
    let surface: MacSurface

    var body: some View {
        PairingForm(link: $workspace.pairingLink, draft: $workspace.pairingDraft,
                    server: workspace.current?.endpoint,
                    localAvailable: workspace.health != nil, device: MacWorkspace.deviceLabel,
                    servers: workspace.discoveredServers.filter { server in
                        !workspace.accounts.contains { $0.id == server.account.id }
                    },
                    requestApproval: { account, display in
                        try await workspace.requestApproval(account, display: display)
                        workspace.pairingDraft = PairingDraft()
                    },
                    cancel: nil,
                    verify: workspace.verify, join: { link, offer, device in
                        try await workspace.join(link, offer: offer, device: device)
                    }, finish: workspace.finishPairing)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                surface.measurePairing(height)
            }
    }
}
