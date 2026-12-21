import Foundation
@testable import MeatboxCore
import Testing

private func inboxRows() throws -> [PendingDecisionSummary] {
    let requests = try mixedRequests()
    var cache = InboxCache()
    try cache.reset(snapshot(requests), account: requests[0].authority.recipientId)
    let now = try Timestamp("2026-06-10T12:00:00Z").date
    return InboxOrdering.project(cache, freshness: .live, now: now).rows
}

@Test func idleUpdateReplacesExistingRowsAtOnce() throws {
    let rows = try inboxRows()
    var buffer = HitTargetStabilityBuffer(0)
    buffer.update(rows, shown: 1)
    buffer.update(Array(rows.dropFirst()), shown: 2)
    #expect(buffer.rows == Array(rows.dropFirst()))
    #expect(buffer.shown == 2)
}

@Test func holdKeepsShownRowsUntilReleaseThenAppliesLatest() throws {
    let rows = try inboxRows()
    var buffer = HitTargetStabilityBuffer(0)
    buffer.update(rows, shown: 1)
    buffer.holding = true
    buffer.update(Array(rows.dropFirst()), shown: 2)
    buffer.update([rows[0]], shown: 3)
    #expect(buffer.rows == rows)
    #expect(buffer.shown == 1)
    buffer.holding = false
    #expect(buffer.rows == [rows[0]])
    #expect(buffer.shown == 3)
}

@Test func releaseWithoutChangesKeepsRows() throws {
    let rows = try inboxRows()
    var buffer = HitTargetStabilityBuffer(0)
    buffer.update(rows, shown: 1)
    buffer.holding = true
    buffer.holding = false
    #expect(buffer.rows == rows)
    #expect(buffer.shown == 1)
}

@Test func holdAppliesToAnEmptyList() throws {
    let rows = try inboxRows()
    var buffer = HitTargetStabilityBuffer(0)
    buffer.holding = true
    buffer.update(rows, shown: 1)
    #expect(buffer.rows.isEmpty)
    buffer.holding = false
    #expect(buffer.rows == rows)
}

@Test func showDuringHoldAppliesAtOnceAndDropsHeldRows() throws {
    let rows = try inboxRows()
    var buffer = HitTargetStabilityBuffer(0)
    buffer.update(rows, shown: 1)
    buffer.holding = true
    buffer.update(Array(rows.dropFirst()), shown: 2)
    buffer.show([rows[0]], shown: 3)
    #expect(buffer.rows == [rows[0]])
    buffer.holding = false
    #expect(buffer.rows == [rows[0]])
    #expect(buffer.shown == 3)
}
