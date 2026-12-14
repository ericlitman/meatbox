import MeatboxCore
import SwiftUI

struct IOSNotificationSettingsView: View {
    let controller: IOSNotificationController

    var body: some View {
        Form {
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
                Text(status).foregroundStyle(.secondary)
            }
            if let accepted = controller.state.serverAcceptedAt {
                LabeledContent("APNs accepted", value: accepted.formatted())
            }
            if let observed = controller.state.clientObservedAt {
                LabeledContent("Observed on this device", value: observed.formatted())
            }
        }
        .navigationTitle("Notifications")
    }
}
