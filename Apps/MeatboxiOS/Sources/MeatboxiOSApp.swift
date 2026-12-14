import MeatboxCore
import SwiftUI
import UIKit

@main
final class MeatboxiOSApp: UIResponder, UIApplicationDelegate {
    let coordinator = IOSAppCoordinator()

    func application(
        _: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        Task { await coordinator.notifications?.didRegister(deviceToken) }
    }

    func application(
        _: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        coordinator.notifications?.registrationFailed(error)
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var launchURL: URL?

    private var coordinator: IOSAppCoordinator? {
        (UIApplication.shared.delegate as? MeatboxiOSApp)?.coordinator
    }

    func scene(
        _ scene: UIScene,
        willConnectTo _: UISceneSession,
        options: UIScene.ConnectionOptions
    ) {
        guard let scene = scene as? UIWindowScene, let coordinator else { return }
        launchURL = options.urlContexts.first?.url
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: InboxRoot(app: coordinator))
        self.window = window
        window.makeKeyAndVisible()
    }

    func scene(_: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if let url = contexts.first?.url {
            coordinator?.open(url)
        }
    }

    func sceneWillEnterForeground(_: UIScene) {
        coordinator?.open(launchURL)
        launchURL = nil
    }

    func sceneDidBecomeActive(_: UIScene) {
        Task { await DeviceCheckActivityController.sweep() }
    }
}

private struct InboxRoot: View {
    @Bindable var app: IOSAppCoordinator

    var body: some View {
        Group {
            if let store = app.inbox {
                IOSInboxView(app: app, store: store)
                    .id(ObjectIdentifier(store))
            } else if app.starting {
                ProgressView()
            } else {
                NavigationStack {
                    IOSPairingSheet(app: app)
                }
            }
        }
        .sheet(isPresented: $app.settings) {
            NavigationStack { IOSPairingSheet(app: app) }
        }
        .onChange(of: app.notifications?.route) {
            if let route = app.notifications?.consumeRoute() {
                Task { await app.follow(route) }
            }
        }
        .alert("Meatbox", isPresented: Binding(
            get: { app.error != nil }, set: {
                if !$0 {
                    app.error = nil
                }
            }
        )) {
            Button("OK") { app.error = nil }
        } message: {
            Text(app.error ?? "")
        }
        .tint(Color(uiColor: .systemIndigo))
    }
}
