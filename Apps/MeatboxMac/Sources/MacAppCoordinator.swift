import AppKit
import MeatboxCore
import SwiftUI
@preconcurrency import UserNotifications

@MainActor
final class MacAppCoordinator: NSObject, NSApplicationDelegate {
    let workspace = MacWorkspace()
    private let surround = NotchSurroundController()
    private lazy var status = StatusItemController(coordinator: self)
    private lazy var main = MacMainWindowController(workspace: workspace)
    private lazy var compact = CompactPanelController(workspace: workspace)
    private lazy var palette = DetachedPaletteController(workspace: workspace)
    private lazy var preferences = NSWindow(
        contentViewController: NSHostingController(rootView: MacSettingsView(workspace: workspace))
    )
    private var monitor: Any?
    private var updates: Task<Void, Never>?
    private var links: [URL] = []

    func applicationDidFinishLaunching(_: Notification) {
        if Bundle.main.bundleURL.pathExtension == "app" {
            workspace.alerts = AppleNotificationCenter(UNUserNotificationCenter.current()) {
                NSApplication.shared.registerForRemoteNotifications()
            }
        }
        workspace.coordinator = self
        workspace.shortcut.invoke = { [weak self] in self?.toggleCompact() }
        workspace.shortcut.register(workspace.shortcut.letter)
        NotificationCenter.default.addObserver(
            self, selector: #selector(displaysChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil
        )
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return keyDown(event)
        }
        openInbox()
        updateAttention()
        followRoutes()
        updates = Task {
            await workspace.start()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                await workspace.refresh()
            }
        }
    }

    func application(
        _: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        Task { await workspace.notifications?.didRegister(deviceToken) }
    }

    func application(
        _: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        workspace.notifications?.registrationFailed(error)
    }

    private func followRoutes() {
        withObservationTracking {
            _ = workspace.notifications?.route
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                while let route = self.workspace.notifications?.consumeRoute() {
                    await self.follow(route)
                }
                self.followRoutes()
            }
        }
    }

    private func follow(_ route: NotificationRoute) async {
        switch route {
        case .review, .receipt:
            let store = workspace.store
            await workspace.refresh()
            guard let store, workspace.store === store else { return }
            show(route.confirmed(by: store.cache))
        case .unavailable:
            show(route)
        }
    }

    private func show(_ route: NotificationRoute) {
        switch route {
        case let .review(id, _), let .receipt(id):
            open(id)
        case let .unavailable(reason):
            workspace.message = reason.explanation
            openInbox()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        openInbox()
        return true
    }

    func applicationWillTerminate(_: Notification) {
        updates?.cancel()
        workspace.helper.stop()
        workspace.shortcut.stop()
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    func application(_: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme == "meatbox" {
            if url.host == "pair" {
                guard !workspace.preview else { continue }
                workspace.pairingLink = url.absoluteString
                settings()
            } else if let account = workspace.current {
                if let id = try? InboxActionController.resolve(url, account: account.id) {
                    open(id)
                } else if workspace.accounts.contains(where: {
                    (try? InboxActionController.resolve(url, account: $0.id)) != nil
                }) {
                    links.append(url)
                }
            } else {
                links.append(url)
            }
        }
    }

    func openQueuedLinks() {
        let pending = links
        links = []
        application(NSApp, open: pending)
    }

    @objc func openInbox() {
        open(nil)
    }

    func open(_ id: RequestId?) {
        compact.hide(restore: false)
        if let id {
            main.surface.select(id)
        }
        main.showWindow(nil)
        NSApp.activate()
        main.window?.makeKeyAndOrderFront(nil)
        updateAttention()
    }

    func detach(_ id: RequestId) {
        palette.surface.select(id)
        workspace.store?.editHere(id, surface: palette.surface.id)
        palette.showWindow(nil)
        palette.window?.makeKeyAndOrderFront(nil)
    }

    func reattach(_ id: RequestId) {
        palette.close()
        open(id)
        workspace.store?.editHere(id, surface: main.surface.id)
    }

    @objc func settings() {
        compact.hide(restore: false)
        preferences.isReleasedWhenClosed = false
        preferences.title = "Meatbox Settings"
        preferences.makeKeyAndOrderFront(nil)
        NSApp.activate()
        updateAttention()
    }

    @objc func toggleCompact() {
        if compact.window?.isVisible == true {
            compact.hide(restore: true)
        } else {
            compact.present()
        }
        updateAttention()
    }

    @objc private func wake() {
        displaysChanged()
        Task { await workspace.refresh() }
    }

    @objc private func displaysChanged() {
        let windows = [main.window, palette.window, preferences].compactMap(\.self)
        for window in windows where window.isVisible {
            if let screen = window.screen ?? DisplayNotchDetector.working {
                window.setFrame(window.constrainFrameRect(window.frame, to: screen), display: true)
            }
        }
        if compact.window?.isVisible == true {
            compact.position()
        }
        updateAttention()
    }

    func updateAttention() {
        let count = workspace.store?.projection.globalActionableCount ?? .unknownUnavailable
        status.update(count)
        let hidden = compact.window?.isVisible == true || UserDefaults.standard.bool(
            forKey: "hideSurround"
        )
        surround.update(count, hidden: hidden) { [weak self] in self?.toggleCompact() }
    }

    func resetSurfaces() {
        palette.close()
        compact.hide(restore: false)
        compact.surface.select(nil)
        main.surface.select(nil)
    }

    private var activeSurface: MacSurface? {
        [main, palette, compact].first { $0.window?.isKeyWindow == true }?.surface
    }

    func sendAnswer() {
        guard let window = NSApp.keyWindow, !window.composing,
              NSApp.currentEvent?.type != .keyDown || NSApp.currentEvent?.isARepeat != true
        else { return }
        activeSurface?.submit?()
    }

    private func selectChoice(_ ordinal: Int, on surface: MacSurface) -> Bool {
        guard let id = surface.selection, let store = workspace.store,
              let request = store.cache.requests[id], case let .choice(spec) = request.interaction,
              spec.choices.indices.contains(ordinal - 1),
              let review = try? workspace.review(request, in: store) else { return false }
        let editor = MacEditor(review: review, surface: surface)
        guard editor.writable else { return false }
        editor.choose(spec.choices[ordinal - 1].id)
        return true
    }

    private func keyDown(_ event: NSEvent) -> NSEvent? {
        guard let window = event.window, window.attachedSheet == nil,
              let surface = activeSurface else { return event }
        let editing = window.firstResponder is NSTextInputClient
        if event.isARepeat, !editing, [36, 49, 76].contains(event.keyCode) {
            return nil
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 36, modifiers == .command {
            if !event.isARepeat, !window.composing {
                surface.submit?()
            }
            return nil
        }
        let digit = modifiers.isEmpty ? event.characters.flatMap { Int($0) } : nil
        if !editing, !event.isARepeat, let digit, selectChoice(digit, on: surface) {
            return nil
        }
        guard event.keyCode == 53, !window.composing else { return event }
        return event.isARepeat ? nil : escape(event, on: surface)
    }

    private func escape(_ event: NSEvent, on surface: MacSurface) -> NSEvent? {
        if surface === compact.surface, surface.selection == nil {
            toggleCompact()
        } else if surface === palette.surface {
            palette.close()
        } else if surface.selection != nil {
            surface.select(nil)
        } else {
            return event
        }
        return nil
    }
}

private extension NSWindow {
    var composing: Bool {
        (firstResponder as? NSTextInputClient)?.hasMarkedText() == true
    }
}
