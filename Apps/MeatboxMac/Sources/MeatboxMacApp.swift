import AppKit
import MeatboxCore
import SwiftUI

@main
struct MeatboxMacApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window(MeatboxRuntime.appName, id: "main") {
            VStack {
                Text(MeatboxRuntime.appName).font(.title)
                Text("Schema \(MeatboxRuntime.schemaVersion)")
                Text(verbatim: MeatboxRuntime.defaultEndpoint)
            }
            .padding()
        }
        .windowResizability(.contentSize)
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        true
    }
}
