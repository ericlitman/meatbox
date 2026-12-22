public enum MacReopenAction: Equatable, Sendable {
    case resumeDetached
    case keepVisible(focusPanel: Bool)
    case openInbox

    public static func resolve(
        detached: Bool,
        visitingPanel: Bool,
        showingReview: Bool,
        hasPendingVisit: Bool,
        canFocusPanel: Bool
    ) -> Self {
        if detached {
            return .resumeDetached
        }
        if visitingPanel, showingReview || hasPendingVisit {
            return .keepVisible(focusPanel: canFocusPanel)
        }
        return .openInbox
    }
}
