import AppKit
import Carbon.HIToolbox
import MeatboxCore
import SwiftUI

extension ActionableCountDisplay {
    var hasPending: Bool {
        switch self {
        case .unknownUnavailable: false
        case let .live(value), let .stale(value): value > 0
        }
    }

    var badge: String {
        switch self {
        case .unknownUnavailable: "?"
        case let .stale(count): "\(count)·"
        case let .live(count): "\(count)"
        }
    }

    var description: String {
        switch self {
        case .unknownUnavailable: "Inbox unavailable"
        case let .stale(count): "Last known count \(count)"
        case let .live(count): "\(count) requests need you"
        }
    }
}

@MainActor
final class StatusItemController {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

    init(coordinator: MacAppCoordinator) {
        let menu = NSMenu()
        for (title, action) in [
            ("Open Inbox", #selector(MacAppCoordinator.openInbox)),
            ("Settings…", #selector(MacAppCoordinator.settings)),
        ] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = coordinator
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Meatbox", action: #selector(NSApplication.terminate(_:)),
                     keyEquivalent: "q")
        item.menu = menu
        let image = NSImage(named: "MeatboxStatusCompact")?.copy() as? NSImage
        image?.size = NSSize(width: 16, height: 16)
        image?.isTemplate = true
        image?.accessibilityDescription = "Meatbox"
        item.button?.image = image
        item.button?.imagePosition = .imageLeading
    }

    func update(_ count: ActionableCountDisplay, showCount: Bool) {
        item.button?.title = !showCount || count == .live(0) ? "" : " \(count.badge)"
        item.button?.toolTip = count.description
        item.button?.setAccessibilityLabel("Meatbox, \(count.description)")
    }
}

@MainActor @Observable
final class GlobalShortcutController {
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private(set) var conflict = false
    private(set) var letter = UserDefaults.standard.string(forKey: "shortcut") ?? "I"
    var invoke: (() -> Void)?

    func register(_ letter: String) {
        guard hotKey == nil || self.letter != letter else { return }
        let previous = self.letter
        let wasRegistered = hotKey != nil
        stop()
        let code = letter == "I" ? kVK_ANSI_I : kVK_ANSI_M
        let identity = EventHotKeyID(signature: 0x4D42_4F58, id: 1)
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &key)
            guard status == noErr, key.signature == 0x4D42_4F58, key.id == 1 else {
                return OSStatus(eventNotHandledErr)
            }
            MainActor.assumeIsolated {
                Unmanaged<GlobalShortcutController>.fromOpaque(context)
                    .takeUnretainedValue().invoke?()
            }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        conflict = result != noErr || RegisterEventHotKey(
            UInt32(code), UInt32(cmdKey | optionKey), identity,
            GetApplicationEventTarget(), 0, &hotKey
        ) != noErr
        if !conflict {
            self.letter = letter
            UserDefaults.standard.set(letter, forKey: "shortcut")
        } else if wasRegistered {
            stop()
            register(previous)
            conflict = true
        }
    }

    func stop() {
        if let hotKey {
            UnregisterEventHotKey(hotKey)
        }
        if let handler {
            RemoveEventHandler(handler)
        }
        hotKey = nil
        handler = nil
    }
}
