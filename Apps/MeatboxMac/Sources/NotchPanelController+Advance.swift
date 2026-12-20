import MeatboxCore

extension NotchPanelController {
    func advance(_ destination: AnswerDestination, answered: RequestId, in store: InboxStore) {
        guard panel.attachedSheet == nil, hostingWindow?.attachedSheet == nil else {
            if pendingVisit == nil {
                pendingAdvance = { [weak self] in
                    self?.advance(destination, answered: answered, in: store)
                }
            }
            return
        }
        let workspace = surface.workspace
        let navigation = destination.navigation(
            answered: answered, showing: surface.selection,
            sameInbox: workspace.store === store && !workspace.switching,
            detached: surface.detached
        )
        switch navigation {
        case nil: return
        case let .review(next)?:
            visit(.review(next))
            if surface.selection == next {
                surface.highlight = store.projection.rows.first { $0.id == next }
            }
        case .attachedInbox?: visit(.inbox)
        case .detachedInbox?: showDetachedInbox()
        }
    }

    private func showDetachedInbox() {
        guard surface.save() else { return }
        surface.navigate(.inbox)
    }
}
