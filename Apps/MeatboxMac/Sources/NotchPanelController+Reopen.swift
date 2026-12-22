import AppKit
import MeatboxCore

extension NotchPanelController {
    func reopen() {
        switch MacReopenAction.resolve(
            detached: surface.detached,
            visitingPanel: panel.visiting,
            showingReview: surface.page.isReview,
            hasPendingVisit: pendingVisit != nil,
            canFocusPanel: panel.isVisible && panel.attachedSheet == nil && NSApp.modalWindow == nil
        ) {
        case .resumeDetached:
            resume()
        case let .keepVisible(focusPanel):
            if focusPanel {
                panel.makeKeyAndOrderFront(nil)
            }
        case .openInbox:
            visit(.inbox)
        }
    }
}
