import MeatboxCore
import SwiftUI
import UIKit

@main
final class MeatboxiOSApp: UIResponder, UIApplicationDelegate {}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo _: UISceneSession,
        options _: UIScene.ConnectionOptions
    ) {
        guard let scene = scene as? UIWindowScene else { return }

        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: VStack {
            Text(MeatboxRuntime.appName).font(.title)
            Text("Schema \(MeatboxRuntime.schemaVersion)")
            Text(verbatim: MeatboxRuntime.defaultEndpoint)
        })
        self.window = window
        window.makeKeyAndVisible()
    }
}
