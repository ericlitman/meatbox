import MeatboxCore
import SwiftUI

struct IOSNotificationSettingsView: View {
    let controller: IOSNotificationController

    var body: some View {
        Section("Notifications") {
            VStack(alignment: .leading, spacing: 2) {
                Text("Decision notifications")
                Text(controller.state.statusText)
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .task { await controller.refreshStatus() }
            Toggle("Sounds", isOn: Binding(
                get: { controller.state.soundsEnabled },
                set: { controller.setSoundsEnabled($0) }
            ))
            .tint(.meatbox)
            if controller.state.canRetry {
                Button("Retry") { Task { await controller.retry() } }
            }
            if controller.state.permission == .denied {
                Button("Open iOS Settings") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            }
        }
    }
}
