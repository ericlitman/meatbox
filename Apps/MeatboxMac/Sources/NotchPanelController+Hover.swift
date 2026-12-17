import AppKit

extension NotchPanelController {
    func observePointer() {
        panel.body.hover = { [weak self] inside in self?.hover(inside) }
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        global = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            self?.outsideClick()
        }
        pointer = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            guard let self, panel.isVisible, !hideCollapsed,
                  surface.page == .collapsed || surface.detached,
                  NSScreen.screens.count > 1, panel.screen != NSScreen.working else { return }
            cancelHover()
            position()
        }
        local = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
            guard let self else { return event }
            let margin = event.window === panel && !panel.bodyContains(event.locationInWindow)
            if event.window == nil || margin {
                outsideClick()
            }
            if hoverExpanded {
                cancelHover()
                position()
            }
            return event
        }
    }

    func cancelHover() {
        hoverTask?.cancel()
        hoverTask = nil
        hoverExpanded = false
    }

    private func hover(_ inside: Bool) {
        cancelHover()
        guard panel.isVisible, !hideCollapsed, !surface.visiting else { return }
        if surface.page == .collapsed {
            hoverExpanded = inside && NSEvent.pressedMouseButtons == 0 &&
                UserDefaults.standard.object(forKey: "previewOnHover") as? Bool != false
            position()
            guard hoverExpanded else { return }
            hoverTask = Task {
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, panel.isVisible, !hideCollapsed,
                      surface.page == .collapsed else { return }
                hoverExpanded = false
                let overBody = panel.bodyScreenRect.contains(NSEvent.mouseLocation)
                if NSEvent.pressedMouseButtons == 0, overBody {
                    screen = panel.screen
                    surface.navigate(.peek)
                }
                position()
            }
        } else if !inside {
            hoverTask = Task {
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled, surface.page == .peek,
                      !panel.bodyScreenRect.contains(NSEvent.mouseLocation) else { return }
                dismiss()
            }
        }
    }
}
