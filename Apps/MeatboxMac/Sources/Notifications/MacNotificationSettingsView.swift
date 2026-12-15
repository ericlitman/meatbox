import MeatboxCore
import SwiftUI

struct MacNotificationSettingsView: View {
    let controller: MacNotificationController

    var body: some View {
        Section("Notifications") {
            Toggle("Decision notifications", isOn: Binding(
                get: { controller.state.enabled },
                set: { enabled in Task { await controller.setEnabled(enabled) } }
            ))
            if controller.state.enabled {
                Picker("Preview", selection: Binding(
                    get: { controller.state.previewMode },
                    set: { mode in Task { await controller.setPreview(mode) } }
                )) {
                    Text("New decision waiting").tag(NotificationPreview.generic)
                    Text("App name only").tag(NotificationPreview.hidden)
                }
            }
            if let status = controller.state.statusText {
                HStack {
                    Text(status).foregroundStyle(.secondary)
                    if controller.state.canRetry {
                        Button("Retry") { Task { await controller.retry() } }
                    }
                }
            }
            if controller.state.enabled, controller.state.permission == .denied {
                Text("System Settings → Notifications → Meatbox → Allow notifications")
            }
        }
    }
}
