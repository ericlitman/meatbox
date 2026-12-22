import Foundation
@testable import MeatboxCore
import Testing

struct MacReopenActionTests {
    struct StateCase: Sendable {
        let detached: Bool
        let visitingPanel: Bool
        let showingReview: Bool
        let hasPendingVisit: Bool
        let canFocusPanel: Bool
        let expected: MacReopenAction
    }

    static let stateCases: [StateCase] = [
        StateCase(detached: false, visitingPanel: false, showingReview: false,
                  hasPendingVisit: false, canFocusPanel: false,
                  expected: .openInbox),
        StateCase(detached: true, visitingPanel: false, showingReview: false,
                  hasPendingVisit: false, canFocusPanel: false,
                  expected: .resumeDetached),
        StateCase(detached: true, visitingPanel: true, showingReview: true,
                  hasPendingVisit: true, canFocusPanel: false,
                  expected: .resumeDetached),
        StateCase(detached: false, visitingPanel: true, showingReview: true,
                  hasPendingVisit: false, canFocusPanel: true,
                  expected: .keepVisible(focusPanel: true)),
        StateCase(detached: false, visitingPanel: true, showingReview: true,
                  hasPendingVisit: false, canFocusPanel: false,
                  expected: .keepVisible(focusPanel: false)),
        StateCase(detached: false, visitingPanel: true, showingReview: false,
                  hasPendingVisit: true, canFocusPanel: false,
                  expected: .keepVisible(focusPanel: false)),
        StateCase(detached: false, visitingPanel: false, showingReview: true,
                  hasPendingVisit: true, canFocusPanel: true,
                  expected: .openInbox),
        StateCase(detached: false, visitingPanel: true, showingReview: false,
                  hasPendingVisit: false, canFocusPanel: true,
                  expected: .openInbox),
    ]

    @Test(arguments: stateCases)
    func stateMatrix(_ item: StateCase) {
        #expect(MacReopenAction.resolve(
            detached: item.detached,
            visitingPanel: item.visitingPanel,
            showingReview: item.showingReview,
            hasPendingVisit: item.hasPendingVisit,
            canFocusPanel: item.canFocusPanel
        ) == item.expected)
    }

    @Test @MainActor
    func cachedTapRoutesBeforeReopenAndKeepsTheReviewVisible() async throws {
        let harness = try ControllerHarness()
        try await harness.store.refresh()
        let event = NotificationEvent(request: harness.request, eventSeq: 1)

        await harness.controller.tapped(event)

        #expect(harness.controller.consumeRoute() == .review(
            event.requestId, revision: event.revision
        ))
        #expect(MacReopenAction.resolve(
            detached: false,
            visitingPanel: true,
            showingReview: true,
            hasPendingVisit: false,
            canFocusPanel: true
        ) == .keepVisible(focusPanel: true))
    }

    @Test @MainActor
    func uncachedTapFinishesAfterReopenAndLeavesTheReviewOpen() async throws {
        let harness = try ControllerHarness()
        let event = NotificationEvent(request: harness.request, eventSeq: 1)
        #expect(MacReopenAction.resolve(
            detached: false,
            visitingPanel: false,
            showingReview: false,
            hasPendingVisit: false,
            canFocusPanel: false
        ) == .openInbox)
        #expect(harness.controller.route == nil)

        await harness.controller.tapped(event)
        #expect(harness.controller.consumeRoute() == .review(
            event.requestId, revision: event.revision
        ))
    }

    @Test(arguments: [false, true]) @MainActor
    func unavailableTapKeepsExplanationWhetherReopenComesFirst(_ reopenFirst: Bool) async throws {
        let harness = try ControllerHarness()
        let event = NotificationEvent(request: harness.request, eventSeq: 1)
        await harness.server.failChanges(true)

        if reopenFirst {
            #expect(MacReopenAction.resolve(
                detached: false,
                visitingPanel: false,
                showingReview: false,
                hasPendingVisit: false,
                canFocusPanel: false
            ) == .openInbox)
        }

        await harness.controller.tapped(event)
        let route = try #require(harness.controller.consumeRoute())
        #expect(route == .unavailable(.refreshFailed))
        #expect(routeExplanation(route) == NotificationRoute.Reason.refreshFailed.explanation)

        if !reopenFirst {
            #expect(MacReopenAction.resolve(
                detached: false,
                visitingPanel: false,
                showingReview: false,
                hasPendingVisit: false,
                canFocusPanel: false
            ) == .openInbox)
        }
    }

    private func routeExplanation(_ route: NotificationRoute) -> String? {
        guard case let .unavailable(reason) = route else { return nil }
        return reason.explanation
    }
}
