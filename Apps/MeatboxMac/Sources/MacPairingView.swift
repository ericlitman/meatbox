import MeatboxCore
import SwiftUI

struct MacPairingView: View {
    @Bindable var workspace: MacWorkspace
    let surface: MacSurface

    var body: some View {
        PairingForm(link: $workspace.pairingLink, server: workspace.current?.endpoint,
                    localAvailable: workspace.health != nil, device: "Meatbox for Mac",
                    cancel: nil,
                    verify: workspace.verify, join: workspace.join, finish: workspace.finishPairing,
                    delivering: { workspace.notifications?.state.delivering == true })
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                surface.measure(height, for: .pairing)
            }
    }
}
