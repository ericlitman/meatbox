import AppKit
import Intents
import MeatboxCore
import SwiftUI
@preconcurrency import UserNotifications
import WebKit

@MainActor
final class MacAppCoordinator: NSObject, NSApplicationDelegate {
    let workspace = MacWorkspace()
    lazy var panel = NotchPanelController(workspace: workspace)
    private lazy var status = StatusItemController(coordinator: self)
    private var restored = false
    private(set) var locked = false
    private var monitor: Any?
    private var updates: Task<Void, Never>?
    private var links: [URL] = []

    func applicationDidFinishLaunching(_: Notification) {
        if Bundle.main.bundleURL.pathExtension == "app" {
            workspace.alerts = AppleNotificationCenter(UNUserNotificationCenter.current()) {
                NSApplication.shared.registerForRemoteNotifications()
            }
        }
        workspace.alerts?.foregroundPresentation = { [weak self] event in
            self?.presentAlert(event) == true
        }
        workspace.coordinator = self
        workspace.shortcut.invoke = { [weak self] in self?.togglePanel() }
        workspace.shortcut.register(workspace.shortcut.letter)
        observeDisplays()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return keyDown(event)
        }
        updateAttention()
        followRoutes()
        updates = Task {
            await workspace.start()
            restored = true
            openQueuedLinks()
            if !workspace.preview, workspace.store == nil, !panel.surface.visiting {
                openInbox()
            }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                await workspace.refresh()
            }
        }
    }

    private func observeDisplays() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(displaysChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil
        )
        let spaces = NSWorkspace.activeSpaceDidChangeNotification
        for name in [spaces, NSWorkspace.didActivateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(displaysChanged), name: name, object: nil
            )
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(displaysChanged),
            name: NSWindow.didChangeBackingPropertiesNotification, object: panel.panel
        )
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(lockChanged), name: Notification.Name(name), object: nil
            )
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
        return false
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
            if !restored {
                links.append(url)
            } else if url.host == "pair" {
                guard !workspace.preview else { continue }
                workspace.pairingLink = url.absoluteString
                panel.visit(.pairing)
            } else if let account = workspace.current {
                if let id = try? InboxActionController.resolve(url, account: account.id) {
                    Task {
                        await workspace.refresh()
                        guard workspace.current?.id == account.id else { return }
                        open(id)
                    }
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
        guard restored else { return }
        let pending = links
        links = []
        application(NSApp, open: pending)
    }

    @objc func openInbox() {
        panel.visit(panel.surface.inbox)
    }

    private func open(_ id: RequestId) {
        guard workspace.store?.cache.requests[id] != nil else {
            workspace.message = "Request unavailable."
            openInbox()
            return
        }
        panel.visit(.review(id))
    }

    @objc func settings() {
        panel.visit(.settings)
    }

    func togglePanel() {
        if panel.active || panel.panel.visiting {
            panel.dismiss(keyboard: true)
        } else {
            panel.resume()
        }
    }

    @objc private func wake() {
        displaysChanged()
        Task { await workspace.refresh() }
    }

    @objc private func displaysChanged() {
        panel.displayChanged()
    }

    @objc private func lockChanged(_ notification: Notification) {
        locked = notification.name.rawValue == "com.apple.screenIsLocked"
        panel.visibilityChanged()
        if locked, !panel.surface.visiting {
            panel.dismiss()
        }
    }

    func applicationDidResignActive(_: Notification) {
        panel.visibilityChanged()
    }

    func applicationDidBecomeActive(_: Notification) {
        panel.visibilityChanged()
    }

    private func presentAlert(_ event: NotificationEvent) -> Bool {
        guard !locked, NSApp.isActive, workspace.current?.id == event.accountId,
              workspace.store?.cache.requests[event.requestId]?.revision.state == .open,
              let notifications = workspace.notifications, notifications.state.enabled,
              notifications.state.review == nil, !panel.surface.visiting,
              INFocusStatusCenter.default.authorizationStatus == .authorized,
              INFocusStatusCenter.default.focusStatus.isFocused == false
        else { return false }
        let generic = notifications.state.previewMode == .generic
        return panel.alert(generic ? "New decision waiting" : "Meatbox")
    }

    func updateAttention() {
        status.update(
            workspace.count,
            showCount: UserDefaults.standard.bool(forKey: "hideSurround")
        )
        panel.panel.update(workspace.count)
        panel.position()
    }

    func resetSurfaces() {
        panel.reset()
    }
}

extension MacAppCoordinator {
    private var activeSurface: MacSurface? {
        panel.active ? panel.surface : nil
    }

    func sendAnswer() {
        guard let window = NSApp.keyWindow, !window.composing, !window.webEditing,
              window.attachedSheet == nil,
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
        guard let window = event.window, window.attachedSheet == nil, !window.webEditing,
              let surface = activeSurface,
              event.window === NSApp.keyWindow else { return event }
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
        if panel.cancelDrag() {
            return nil
        }
        if let field = event.window?.firstResponder as? NSTextView, field.isEditable {
            event.window?.makeFirstResponder(nil)
        } else if surface.detached {
            panel.dismiss(keyboard: true)
        } else if surface.selection != nil || surface.page == .settings {
            panel.back()
        } else {
            panel.dismiss(keyboard: true)
        }
        return nil
    }
}

private extension NSWindow {
    var webEditing: Bool {
        var view = firstResponder as? NSView
        while let current = view {
            if current is WKWebView {
                return true
            }
            view = current.superview
        }
        return false
    }

    var composing: Bool {
        (firstResponder as? NSTextInputClient)?.hasMarkedText() == true
    }
}
