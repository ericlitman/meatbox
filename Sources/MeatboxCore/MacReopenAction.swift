public enum MacReopenAction: Equatable, Sendable {
    case resumeDetached
    case keepVisible(focusPanel: Bool)
    case openInbox

    // swiftlint:disable:next function_parameter_count
    public static func resolve(
        detached: Bool,
        visitingPanel: Bool,
        showingReview: Bool,
        hasPendingVisit: Bool,
        panelVisible: Bool,
        hasModalOrSheet: Bool
    ) -> Self {
        if detached {
            return .resumeDetached
        }
        if visitingPanel, showingReview || hasPendingVisit {
            return .keepVisible(focusPanel: panelVisible && !hasModalOrSheet)
        }
        return .openInbox
    }
}
