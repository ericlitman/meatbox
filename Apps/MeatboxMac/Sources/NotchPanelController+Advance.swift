import AppKit
import MeatboxCore

extension NotchPanelController {
    func advance(_ destination: AnswerDestination, answered: RequestId, in store: InboxStore) {
        let workspace = surface.workspace
        if workspace.store === store {
            SoundFeedback.playSubmit(enabled: workspace.notifications?.state.soundsEnabled ?? true)
        }
        advance(destination, answered: answered, in: store, focused: attachedInFocus)
    }

    private func advance(
        _ destination: AnswerDestination, answered: RequestId, in store: InboxStore, focused: Bool
    ) {
        guard panel.attachedSheet == nil, hostingWindow?.attachedSheet == nil else {
            if pendingVisit == nil {
                pendingAdvance = { [weak self] in
                    guard let self else { return }
                    let unclaimed = focused && NSApp.keyWindow == nil
                    advance(destination, answered: answered, in: store,
                            focused: attachedInFocus || unclaimed)
                }
            }
            return
        }
        let workspace = surface.workspace
        let navigation = destination.navigation(
            answered: answered, showing: surface.selection,
            sameInbox: workspace.store === store && !workspace.switching,
            detached: surface.detached, focused: focused, connected: store.freshness == .live
        )
        switch navigation {
        case nil: return
        case let .attachedReview(next)?:
            visit(.review(next))
            highlight(next, in: store)
        case let .detachedReview(next)?:
            show(.review(next))
            highlight(next, in: store)
        case .attachedInbox?: visit(.inbox)
        case .detachedInbox?: show(.inbox)
        case .closeAttached?: dismiss(keyboard: true)
        }
    }

    func show(_ page: MacSurface.Page) {
        guard surface.save() else { return }
        surface.navigate(page)
        visibilityChanged()
    }

    func canStep(_ offset: Int) -> Bool {
        !sheetAttached && hostingWindow?.composing != true && surface.neighbor(offset) != nil
    }

    func step(_ offset: Int) {
        guard canStep(offset), let store = surface.workspace.store,
              let next = surface.neighbor(offset) else { return }
        visit(.review(next))
        highlight(next, in: store)
    }

    private func highlight(_ next: RequestId, in store: InboxStore) {
        guard surface.selection == next else { return }
        surface.highlight = store.unfilteredProjection.rows.first { $0.id == next }
    }
}
