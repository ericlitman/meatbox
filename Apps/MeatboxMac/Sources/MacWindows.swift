import AppKit
import MeatboxCore
import SwiftUI

@MainActor @Observable
final class MacSurface {
    let id = UUID()
    let workspace: MacWorkspace
    private(set) var selection: RequestId?
    var highlight: PendingDecisionSummary?
    var stale = false
    var submit: (() -> Void)?

    init(workspace: MacWorkspace) {
        self.workspace = workspace
    }

    func select(_ request: RequestId?) {
        if selection != request {
            release()
        }
        selection = request
        if let request, workspace.store?.editOwners[request] == nil {
            workspace.store?.editHere(request, surface: id)
        }
    }

    func release() {
        submit = nil
        highlight = nil
        if let selection {
            workspace.store?.release(selection, surface: id)
        }
    }
}

class ReviewWindowController: NSWindowController, NSWindowDelegate {
    let surface: MacSurface

    init(window: NSWindow, workspace: MacWorkspace) {
        surface = MacSurface(workspace: workspace)
        super.init(window: window)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.title = MeatboxRuntime.appName
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func windowWillClose(_: Notification) {
        surface.release()
    }

    override func showWindow(_ sender: Any?) {
        surface.select(surface.selection)
        super.showWindow(sender)
    }
}

final class MacMainWindowController: ReviewWindowController {
    init(workspace: MacWorkspace) {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1040, height: 720),
                              styleMask: [
                                  .titled,
                                  .resizable,
                                  .closable,
                                  .miniaturizable,
                                  .fullSizeContentView,
                              ],
                              backing: .buffered, defer: true)
        super.init(window: window, workspace: workspace)
        window.toolbar = NSToolbar()
        let view = NSHostingView(rootView: MacInboxSplitView(surface: surface))
        view.sizingOptions = []
        window.contentView = view
        window.minSize = CGSize(width: 370, height: 400)
        window.center()
        window.setFrameAutosaveName("Meatbox Inbox")
    }
}

final class DetachedPaletteController: ReviewWindowController {
    init(workspace: MacWorkspace) {
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 490, height: 640),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow],
                            backing: .buffered, defer: true)
        super.init(window: panel, workspace: workspace)
        panel.hidesOnDeactivate = false
        panel.level = .floating
        let root = PaletteView(surface: surface) { [weak panel] pinned in
            panel?.level = pinned ? .floating : .normal
        }
        let view = NSHostingView(rootView: root)
        view.sizingOptions = []
        panel.contentView = view
        panel.minSize = CGSize(width: 360, height: 320)
        panel.center()
        panel.setFrameAutosaveName("Meatbox Palette")
    }
}

private struct PaletteView: View {
    let surface: MacSurface
    let pin: (Bool) -> Void
    @State private var pinned = true

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Toggle("Stay on Top", isOn: $pinned)
                    .onChange(of: pinned) { _, value in pin(value) }
                Spacer()
                Button("Reattach") {
                    if let id = surface.selection {
                        surface.workspace.coordinator?.reattach(id)
                    }
                }
            }.padding(12)
            Divider()
            MacReaderDestination(surface: surface)
        }.background(Color(nsColor: .windowBackgroundColor)).tint(.meatbox)
    }
}

private final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool {
        true
    }
}

final class CompactPanelController: ReviewWindowController {
    private var previous: NSRunningApplication?

    init(workspace: MacWorkspace) {
        let panel = KeyPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: true)
        super.init(window: panel, workspace: workspace)
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        let view = NSHostingView(rootView: CompactView(surface: surface))
        view.sizingOptions = []
        panel.contentView = view
    }

    func position() {
        guard let screen = DisplayNotchDetector.working else { return }
        let frame = DisplayNotchDetector.frame(on: screen, size: CGSize(width: 440, height: 560))
        window?.setFrame(frame, display: true)
    }

    func present() {
        previous = NSWorkspace.shared.frontmostApplication
        if let store = surface.workspace.store {
            let rows = InboxOrdering.project(store.cache, freshness: store.freshness).rows
            let open = rows.filter {
                $0.actionable && !store.cache.muted.contains($0.projectId)
                    && (store.cache.snoozed[$0.id] ?? .distantPast) <= Date()
            }
            let resume = open.first { $0.id == surface.selection }
            let target = resume ?? (open.count == 1 ? open.first : nil)
            if let row = target, let request = try? store.request(for: row), request.compact {
                surface.select(row.id)
            } else {
                surface.select(nil)
            }
        }
        position()
        window?.makeKeyAndOrderFront(nil)
    }

    func hide(restore: Bool) {
        guard window?.isVisible == true else { return }
        surface.release()
        window?.orderOut(nil)
        if restore, NSApp.isActive, let previous, !previous.isActive {
            previous.activate()
        }
        previous = nil
        surface.workspace.coordinator?.updateAttention()
    }

    func windowDidResignKey(_: Notification) {
        if window?.attachedSheet == nil, window?.isVisible == true {
            hide(restore: false)
        }
    }
}

extension DecisionRequest {
    var compact: Bool {
        guard evidence.attachments.isEmpty,
              ContractCompatibility.checkWriteSupport(self).isEmpty else { return false }
        switch interaction {
        case .choice, .response: return true
        default: return false
        }
    }
}

private struct CompactView: View {
    let surface: MacSurface

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if surface.selection != nil {
                    Button("Inbox", systemImage: "chevron.left") { surface.select(nil) }
                } else {
                    Text("Meatbox").font(.headline)
                }
                Spacer()
                Button("Open in Window") { openInWindow() }
                Button("Dismiss", systemImage: "xmark.circle") {
                    surface.workspace.coordinator?.toggleCompact()
                }.labelStyle(.iconOnly)
            }.padding(14)
            Divider()
            if let store = surface.workspace.store {
                if surface.selection == nil {
                    MacQueueView(store: store, surface: surface, compact: true)
                } else {
                    if let id = surface.selection, store.cache.requests[id]?.compact == true {
                        MacReaderDestination(surface: surface)
                    } else {
                        ContentUnavailableView("Review in window", systemImage: "macwindow")
                    }
                }
            } else {
                ConnectionView(workspace: surface.workspace)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: 0.085))
        .clipShape(.rect(bottomLeadingRadius: 18, bottomTrailingRadius: 18))
        .environment(\.colorScheme, .dark)
        .tint(.meatbox)
    }

    private func openInWindow() {
        let coordinator = surface.workspace.coordinator
        guard surface.selection == nil, let row = surface.highlight else {
            coordinator?.open(surface.selection)
            return
        }
        guard (try? surface.workspace.store?.request(for: row)) != nil else {
            surface.stale = true
            return
        }
        coordinator?.open(row.id)
    }
}
