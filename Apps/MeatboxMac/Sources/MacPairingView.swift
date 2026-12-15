import MeatboxCore
import SwiftUI

struct MacPairingView: View {
    @Bindable var workspace: MacWorkspace
    let surface: MacSurface

    var body: some View {
        PairingForm(link: $workspace.pairingLink, server: workspace.current?.endpoint,
                    localAvailable: workspace.health != nil, device: "Meatbox for Mac",
                    cancel: {
                        if workspace.current != nil {
                            workspace.coordinator?.openInbox()
                        } else {
                            workspace.coordinator?.panel.dismiss()
                        }
                    },
                    verify: workspace.verify, join: workspace.join, finish: workspace.finishPairing,
                    details: { expanded in
                        surface.pairingDetails = expanded
                        workspace.coordinator?.panel.position()
                    })
    }
}
