import MeatboxCore
import SwiftUI

struct MacNotificationSettingsView: View {
    let controller: MacNotificationController

    var body: some View {
        Section {
            LabeledContent("Decision notifications", value: controller.state.statusText)
            if controller.state.canRetry {
                Button("Retry") { Task { await controller.retry() } }
            }
        } header: {
            Text("Notifications")
        } footer: {
            if controller.state.permission == .denied {
                Text("System Settings → Notifications → Meatbox → Allow notifications")
            }
        }
    }
}
