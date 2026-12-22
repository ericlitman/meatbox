import AppKit
import MeatboxCore
import SwiftUI

struct MacNotificationSettingsView: View {
    let controller: MacNotificationController

    var body: some View {
        Section("Notifications") {
            LabeledContent("Decision notifications", value: controller.state.statusText)
            Toggle("Sounds", isOn: Binding(
                get: { controller.state.soundsEnabled },
                set: { controller.setSoundsEnabled($0) }
            ))
            .tint(Color.meatbox)
            if controller.state.canRetry {
                Button("Retry") { Task { await controller.retry() } }
            }
            if controller.state.permission == .denied {
                Button("Open System Settings") {
                    let pane = "com.apple.Notifications-Settings.extension"
                    let id = Bundle.main.bundleIdentifier ?? ""
                    if let url = URL(string: "x-apple.systempreferences:\(pane)?id=\(id)") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
    }
}
