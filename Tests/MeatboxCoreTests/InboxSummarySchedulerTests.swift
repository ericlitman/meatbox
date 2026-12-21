import Foundation
@testable import MeatboxCore
import Testing

private struct TestSummaryInput: Equatable, Sendable {
    let id: String
    let revision: UInt32
}

struct InboxSummarySchedulerTests {
    @Test func initialSchedulingStartsOnlyForNonEmptyInputs() {
        var scheduler = InboxSummaryScheduler<Int, TestSummaryInput, String>()
        #expect(scheduler.schedule([], in: 1) == .keep)
        let inputs = [TestSummaryInput(id: "req-1", revision: 1)]
        #expect(scheduler.schedule(inputs, in: 1) == .start(1))
        #expect(scheduler.isActive(1))
    }

    @Test @MainActor func unfilteredProjectionIncludesRowsHiddenByActiveFilter() async throws {
        let open = try mixedRequests().filter { $0.revision.state == .open }
        let root = testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let account = AccountDirectory(root: root, accountId: open[0].authority.recipientId)
        let engine = try SyncEngine(
            account: account,
            transport: ReplayTransport(snapshot(open), drops: 0, token: "a")
        )
        defer { engine.drafts.close() }
        let store = InboxStore(engine: engine)
        try await store.refresh()
        let baseline = store.projection[.toAnswer].map(\.id)
        #expect(!baseline.isEmpty)
        store.filter.search = "nonexistent-filter-term-xyz"
        #expect(store.projection[.toAnswer].isEmpty)
        #expect(store.unfilteredProjection[.toAnswer].map(\.id) == baseline)
    }

    @Test func identicalRefreshDuringInFlightAndSettledRunDoesNotCancel() {
        var scheduler = InboxSummaryScheduler<Int, TestSummaryInput, String>()
        let inputs = [
            TestSummaryInput(id: "req-1", revision: 1),
            TestSummaryInput(id: "req-2", revision: 1),
        ]
        #expect(scheduler.schedule(inputs, in: 1) == .start(1))
        #expect(scheduler.schedule(inputs, in: 1) == .keep)
        #expect(scheduler.isActive(1))

        let published = scheduler.publish("One", accepted: "One", for: "k1", token: 1)
        #expect(published)
        scheduler.finish(token: 1, completed: true)
        #expect(!scheduler.isActive(1))
        #expect(scheduler.schedule(inputs, in: 1) == .keep)
    }

    @Test func revisionReplacementStartsNewRun() {
        var scheduler = InboxSummaryScheduler<Int, TestSummaryInput, String>()
        let first = [TestSummaryInput(id: "req-1", revision: 1)]
        let second = [TestSummaryInput(id: "req-1", revision: 2)]
        #expect(scheduler.schedule(first, in: 1) == .start(1))
        #expect(scheduler.schedule(second, in: 1) == .start(2))
        #expect(!scheduler.isActive(1))
        #expect(scheduler.isActive(2))
    }

    @Test func storeReplacementStartsNewRunWhileInFlightOrSettled() {
        var scheduler = InboxSummaryScheduler<Int, TestSummaryInput, String>()
        let inputs = [TestSummaryInput(id: "req-1", revision: 1)]
        #expect(scheduler.schedule(inputs, in: 1) == .start(1))
        #expect(scheduler.schedule(inputs, in: 2) == .start(2))
        scheduler.finish(token: 2, completed: true)
        #expect(scheduler.schedule(inputs, in: 2) == .keep)
        #expect(scheduler.schedule(inputs, in: 3) == .start(3))
    }

    @Test func availabilityRecoveryReschedulesAfterEarlyExitAndEmptyInputs() {
        var scheduler = InboxSummaryScheduler<Int, TestSummaryInput, String>()
        let inputs = [TestSummaryInput(id: "req-1", revision: 1)]
        #expect(scheduler.schedule(inputs, in: 1) == .start(1))
        scheduler.finish(token: 1, completed: false)
        #expect(!scheduler.isActive(1))
        #expect(scheduler.schedule(inputs, in: 1) == .start(2))

        #expect(scheduler.schedule([], in: 1) == .cancel)
        #expect(!scheduler.isActive(2))
        #expect(scheduler.schedule(inputs, in: 1) == .start(3))

        scheduler.finish(token: 3, completed: true)
        #expect(scheduler.schedule([], in: 1) == .keep)
        #expect(scheduler.schedule(inputs, in: 1) == .start(4))
    }

    @Test func staleTokenPublicationsAndFinishesAreRejected() {
        var scheduler = InboxSummaryScheduler<Int, TestSummaryInput, String>()
        let first = [TestSummaryInput(id: "req-1", revision: 1)]
        let second = [TestSummaryInput(id: "req-1", revision: 2)]
        #expect(scheduler.schedule(first, in: 1) == .start(1))
        #expect(scheduler.schedule(second, in: 1) == .start(2))

        let stalePublished = scheduler.publish("Stale", accepted: "Stale", for: "k1", token: 1)
        #expect(!stalePublished)
        #expect(scheduler.results.isEmpty)
        #expect(scheduler.acceptedText(for: "k1") == nil)
        #expect(!scheduler.hasResult(for: "k1"))

        scheduler.finish(token: 1, completed: true)
        #expect(scheduler.isActive(2))

        let freshPublished = scheduler.publish("Fresh", accepted: "Fresh", for: "k2", token: 2)
        #expect(freshPublished)
        #expect(scheduler.results == ["k2": "Fresh"])
        #expect(scheduler.acceptedText(for: "k2") == "Fresh")
    }

    @Test func holdingReleaseAndClearPreserveStateInvariants() {
        var scheduler = InboxSummaryScheduler<Int, TestSummaryInput, String>()
        let inputs = [TestSummaryInput(id: "req-1", revision: 1)]
        #expect(scheduler.schedule(inputs, in: 1) == .start(1))

        scheduler.setHolding(true)
        #expect(scheduler.holding)
        let held = scheduler.publish("Held summary", accepted: "Held summary", for: "k1", token: 1)
        #expect(held)
        #expect(scheduler.results.isEmpty)
        #expect(scheduler.hasPending)
        #expect(scheduler.hasResult(for: "k1"))

        scheduler.setHolding(false)
        #expect(!scheduler.holding)
        #expect(!scheduler.hasPending)
        #expect(scheduler.results == ["k1": "Held summary"])

        scheduler.setHolding(true)
        let pendingTwo = scheduler.publish("Pending two", accepted: nil, for: "k2", token: 1)
        #expect(pendingTwo)
        scheduler.clear()
        #expect(!scheduler.holding)
        #expect(!scheduler.hasPending)
        #expect(scheduler.results.isEmpty)
        #expect(scheduler.acceptedText(for: "k1") == nil)
        #expect(!scheduler.isActive(1))
        let afterClear = scheduler.publish("After clear", accepted: "After clear", for: "k1",
                                           token: 1)
        #expect(!afterClear)

        #expect(scheduler.schedule(inputs, in: 1) == .start(2))
        let oldToken = scheduler.publish("Old token", accepted: "Old token", for: "k1", token: 1)
        #expect(!oldToken)
    }
}
