import MeatboxCore
import SwiftUI
import UIKit
@preconcurrency import UserNotifications

@main
final class MeatboxiOSApp: UIResponder, UIApplicationDelegate {
    let coordinator = IOSAppCoordinator()

    func application(
        _: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        coordinator.alerts.registered(deviceToken)
    }

    func application(
        _: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        coordinator.alerts.failed(error)
    }

    func application(
        _: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        await coordinator.handleRemoteNotification(userInfo)
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    private var coordinator: IOSAppCoordinator? {
        (UIApplication.shared.delegate as? MeatboxiOSApp)?.coordinator
    }

    func scene(
        _ scene: UIScene,
        willConnectTo _: UISceneSession,
        options: UIScene.ConnectionOptions
    ) {
        guard let scene = scene as? UIWindowScene, let coordinator else { return }
        let launchURL = options.urlContexts.first?.url ?? options.userActivities.compactMap {
            $0.activityType == NSUserActivityTypeBrowsingWeb ? $0.webpageURL : nil
        }.first
        let tap = options.notificationResponse.flatMap { response in
            response.actionIdentifier == UNNotificationDefaultActionIdentifier
                ? NotificationEvent(userInfo: response.notification.request.content.userInfo) : nil
        }
        if let tap {
            coordinator.launched(from: tap)
        }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: InboxRoot(app: coordinator))
        self.window = window
        window.makeKeyAndVisible()
        coordinator.prepareForForeground()
        coordinator.open(launchURL)
    }

    func scene(_: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if let url = contexts.first?.url {
            coordinator?.open(url)
        }
    }

    func scene(_: UIScene, continue userActivity: NSUserActivity) {
        guard userActivity.activityType == NSUserActivityTypeBrowsingWeb,
              let url = userActivity.webpageURL else { return }
        coordinator?.open(url)
    }

    func sceneWillEnterForeground(_: UIScene) {
        coordinator?.prepareForForeground()
    }

    func sceneWillResignActive(_: UIScene) {
        coordinator?.resignPendingDrafts()
        coordinator?.approval.stop()
        coordinator?.resignLiveSync()
    }

    func sceneDidBecomeActive(_: UIScene) {
        guard let coordinator else { return }
        coordinator.prepareForForeground()
        guard !coordinator.showsSample else { return }
        Task {
            try? await coordinator.inbox?.reloadFromDisk()
            coordinator.startLiveSync()
        }
        coordinator.monitorApprovals()
        Task { await coordinator.activateCloudAlerts() }
        Task { await coordinator.notifications?.reconnect() }
        Task { await DeviceCheckActivityController.sweep() }
    }
}

extension IOSAppCoordinator {
    var showsSample: Bool {
        demo != nil || openingSample
    }

    func shareSounds(_ enabled: Bool) {
        do { try storage?.silenceAlerts(!enabled) } catch {
            CloudKitAlerts.log.error("Sharing the sound choice failed: \(error)")
        }
    }

    func activateCloudAlerts() async {
        guard !showsSample else { return }
        await openCloudInbox()
        await cloudAlerts.activate()
        await notifications?.refreshStatus()
    }

    func loadDemoFixtures() throws -> Bool {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--demo-fixtures"),
              arguments.indices.contains(index + 1) else { return false }
        let path = arguments[index + 1]
        let fixtures = try FixtureInbox(path: path)
        unsupported = fixtures.unsupported
        let preview = try fixtures.store()
        attachments = AttachmentStore(fixturesAt: URL(filePath: path),
                                      account: preview.engine.drafts.account)
        demo = preview
        return true
    }
}

private struct InboxRoot: View {
    @Bindable var app: IOSAppCoordinator
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let palette = ReaderPalette(tokens: DesignTokens(
            scheme == .dark ? .dark : .light, increasedContrast: contrast == .increased
        ))
        Group {
            if let storageError = app.storageError {
                ContentUnavailableView("Shared storage unavailable",
                                       systemImage: "externaldrive.badge.exclamationmark",
                                       description: Text(storageError))
            } else if !app.pairing, let store = app.inbox {
                IOSInboxView(app: app, store: store)
                    .id(ObjectIdentifier(store))
            } else if app.starting {
                ProgressView("Loading inbox…")
            } else {
                NavigationStack {
                    IOSPairingSheet(app: app)
                }
            }
        }
        .environment(\.palette, palette)
        .task(id: app.shouldBrowse) {
            if app.shouldBrowse {
                await app.browse()
            }
        }
        .task(id: app.awaitsCloudInbox) { await app.awaitCloudInbox() }
        .sheet(isPresented: $app.settings) {
            IOSSettingsSheet(app: app)
                .environment(\.palette, palette)
                .tint(.meatbox)
        }
        .sheet(isPresented: Binding(get: {
            app.approval.request != nil && !app.settings && !app.pairing
                && app.demo == nil && !app.openingSample
        }, set: { _ in })) { PairingPrompt(approval: app.approval) }
        .onChange(of: app.notifications?.route, initial: true) {
            app.followRoutes()
        }
        .onChange(of: app.notifications?.state.soundsEnabled, initial: true) { _, enabled in
            if let enabled {
                app.shareSounds(enabled)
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
        .tint(.meatbox)
    }
}

private struct IOSSettingsSheet: View {
    let app: IOSAppCoordinator
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var about = false

    var body: some View {
        content
            .fullScreenCover(isPresented: $about) { AboutView() }
    }

    @ViewBuilder
    private var content: some View {
        if app.interactiveDemo {
            if horizontalSizeClass == .regular {
                NavigationStack { IOSSettingsView(app: app, about: $about) }
                    .presentationSizing(.form)
            } else {
                NavigationStack { IOSSettingsView(app: app, about: $about) }
                    .presentationDetents(
                        dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium, .large]
                    )
                    .presentationDragIndicator(.visible)
            }
        } else {
            NavigationStack { IOSSettingsView(app: app, about: $about) }
        }
    }
}
