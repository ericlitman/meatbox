import MeatboxCore
import SwiftUI

struct IOSNotificationSettingsView: View {
    let controller: IOSNotificationController

    var body: some View {
        Section("Notifications") {
            Toggle(isOn: Binding(
                get: { controller.state.enabled },
                set: { enabled in Task { await controller.setEnabled(enabled) } }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Decision notifications")
                    Text(controller.state.statusText ?? "Off")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if controller.state.canRetry {
                Button("Retry") { Task { await controller.retry() } }
            }
            if controller.state.enabled {
                Picker("Preview", selection: Binding(
                    get: { controller.state.previewMode },
                    set: { mode in Task { await controller.setPreview(mode) } }
                )) {
                    Text("New decision waiting").tag(NotificationPreview.generic)
                    Text("App name only").tag(NotificationPreview.hidden)
                }
            }
            if controller.state.enabled, controller.state.permission == .denied {
                Button("Open iOS Settings") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            }
        }
    }
}
