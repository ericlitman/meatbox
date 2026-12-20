import MeatboxCore

extension NotchPanelController {
    func advance(_ destination: AnswerDestination, answered: RequestId, in store: InboxStore) {
        let workspace = surface.workspace
        let navigation = destination.navigation(
            answered: answered, showing: surface.selection,
            sameInbox: workspace.store === store && !workspace.switching,
            detached: surface.detached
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
        }
    }

    private func show(_ page: MacSurface.Page) {
        guard surface.save() else { return }
        surface.navigate(page)
        visibilityChanged()
    }

    private func highlight(_ next: RequestId, in store: InboxStore) {
        guard surface.selection == next else { return }
        surface.highlight = store.projection.rows.first { $0.id == next }
    }
}
