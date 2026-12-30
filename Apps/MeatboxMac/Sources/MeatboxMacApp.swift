import AppKit
import MeatboxCore

@main @MainActor
enum MeatboxMacApp {
    static func main() {
        try? EnrollmentKeychain.migrateAll()
        let app = NSApplication.shared
        let delegate = MacAppCoordinator()
        app.delegate = delegate
        let bar = NSMenu()
        let application = menu("Meatbox", in: bar)
        application.addItem(withTitle: "About Meatbox", action: #selector(delegate.about),
                            keyEquivalent: "").target = delegate
        application.addItem(.separator())
        application.addItem(withTitle: "Settings…", action: #selector(delegate.settings),
                            keyEquivalent: ",").target = delegate
        if delegate.updater != nil {
            application.addItem(withTitle: "Check for Updates…",
                                action: #selector(delegate.checkForUpdates), keyEquivalent: "")
                .target = delegate
        }
        application.addItem(.separator())
        application.addItem(withTitle: "Hide Meatbox", action: #selector(app.hide(_:)),
                            keyEquivalent: "h")
        application.addItem(withTitle: "Quit Meatbox", action: #selector(app.terminate(_:)),
                            keyEquivalent: "q")
        buildFileMenu(in: bar, delegate: delegate)
        let edit = menu("Edit", in: bar)
        for (title, key, action) in [
            ("Undo", "z", Selector(("undo:"))), ("Cut", "x", #selector(NSText.cut(_:))),
            ("Copy", "c", #selector(NSText.copy(_:))), ("Paste", "v", #selector(NSText.paste(_:))),
            ("Select All", "a", #selector(NSText.selectAll(_:))),
        ] {
            edit.addItem(withTitle: title, action: action, keyEquivalent: key)
        }
        app.windowsMenu = menu("Window", in: bar)
        app.mainMenu = bar
        withExtendedLifetime(delegate) { app.run() }
    }

    private static func buildFileMenu(in bar: NSMenu, delegate: MacAppCoordinator) {
        let file = menu("File", in: bar)
        for (title, key, action) in [
            ("Open Inbox", "n", #selector(delegate.openInbox)),
            ("Refresh", "r", #selector(delegate.refresh)),
            ("Send Answer", "\r", #selector(delegate.sendAnswer)),
            ("Talk It Through", "t", #selector(delegate.talkItThrough)),
        ] {
            file.addItem(withTitle: title, action: action, keyEquivalent: key).target = delegate
        }
        for (title, key, action) in [
            ("Previous Card", "[", #selector(delegate.previousCard)),
            ("Next Card", "]", #selector(delegate.nextCard)),
        ] {
            let item = file.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = [.command, .shift]
            item.target = delegate
        }
        file.addItem(withTitle: "Close", action: #selector(delegate.closeWindow),
                     keyEquivalent: "w").target = delegate
    }

    private static func menu(_ title: String, in bar: NSMenu) -> NSMenu {
        let menu = NSMenu(title: title)
        let item = NSMenuItem()
        item.submenu = menu
        bar.addItem(item)
        return menu
    }
}
