import AppKit
import Carbon.HIToolbox
import MeatboxCore
import SwiftUI

@MainActor
enum DisplayNotchDetector {
    static var working: NSScreen? {
        NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    }

    static func frame(on screen: NSScreen, size: CGSize) -> CGRect {
        let area = screen.visibleFrame
        let top = min(area.maxY, screen.frame.maxY - screen.safeAreaInsets.top)
        var center = screen.frame.midX
        let left = screen.auxiliaryTopLeftArea
        let right = screen.auxiliaryTopRightArea
        if screen.safeAreaInsets.top > 0, let left, let right {
            center = (left.maxX + right.minX) / 2
        }
        let width = min(size.width, area.width)
        let height = min(size.height, top - area.minY)
        let origin = min(max(center - width / 2, area.minX), area.maxX - width)
        return CGRect(x: origin, y: top - height, width: width, height: height)
    }
}

extension ActionableCountDisplay {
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
        case let .stale(count): "Offline, last known count \(count)"
        case let .live(count): "\(count) requests need you"
        }
    }
}

@MainActor
final class NotchSurroundController {
    private let panel = NSPanel(contentRect: .zero,
                                styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: true)
    private var displayed: ActionableCountDisplay?

    init() {
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary,
                                    .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
    }

    func update(_ count: ActionableCountDisplay, hidden: Bool, open: @escaping () -> Void) {
        guard !hidden, count != .live(0), let screen = DisplayNotchDetector.working else {
            panel.orderOut(nil)
            return
        }
        if displayed != count {
            displayed = count
            let mark = Button(action: open) {
                HStack(spacing: 7) {
                    Circle().fill(Color.meatbox).frame(width: 7, height: 7)
                    Text(count.badge).font(.headline.monospacedDigit())
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .frame(height: 25)
                .background(.black, in: .rect(bottomLeadingRadius: 13, bottomTrailingRadius: 13))
            }
            .buttonStyle(.plain)
            .environment(\.colorScheme, .dark)
            .accessibilityLabel(count.description)
            .help("Open compact panel")
            panel.contentView = NSHostingView(rootView: mark)
        }
        if let size = panel.contentView?.fittingSize {
            panel.setFrame(DisplayNotchDetector.frame(on: screen, size: size), display: true)
        }
        if !panel.isVisible {
            panel.orderFrontRegardless()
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
            ("Toggle Compact Panel", #selector(MacAppCoordinator.toggleCompact)),
            ("Settings / Pairing", #selector(MacAppCoordinator.settings)),
        ] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = coordinator
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Meatbox", action: #selector(NSApplication.terminate(_:)),
                     keyEquivalent: "q")
        item.menu = menu
        item.button?.image = NSImage(systemSymbolName: "tray", accessibilityDescription: "Meatbox")
        item.button?.imagePosition = .imageLeading
    }

    func update(_ count: ActionableCountDisplay) {
        item.button?.title = count == .live(0) ? "" : " \(count.badge)"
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
        stop()
        self.letter = letter
        UserDefaults.standard.set(letter, forKey: "shortcut")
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
