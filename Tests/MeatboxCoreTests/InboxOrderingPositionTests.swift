import Foundation
@testable import MeatboxCore
import Testing

struct PositionCase: Sendable {
    let held: String?
    let shown: [String]
    let expected: Int?
}

@Test(arguments: [
    PositionCase(held: nil, shown: ["verify", "study", "record", "clips"], expected: 0),
    PositionCase(held: nil, shown: [], expected: nil),
    PositionCase(held: "record", shown: [], expected: nil),
    PositionCase(held: "record", shown: ["study", "record", "clips"], expected: 1),
    PositionCase(held: "record", shown: ["verify", "study", "record", "clips"], expected: 2),
    PositionCase(held: "record", shown: ["verify", "study", "clips"], expected: 2),
    PositionCase(held: "record", shown: ["verify", "clips"], expected: 1),
    PositionCase(held: "clips", shown: ["verify", "study", "record"], expected: 2),
])
func heldRowPosition(_ entry: PositionCase) throws {
    let newestFirst = ["verify", "study", "record", "clips"]
    let requests = try mixedRequests().compactMap { request -> DecisionRequest? in
        let id = request.identity.requestId.stringValue
        guard let age = newestFirst.firstIndex(of: id) else { return nil }
        return try request.updating(.open, updatedAt: Timestamp("2026-06-10T10:0\(9 - age):00Z"))
    }
    var cache = InboxCache()
    try cache.reset(snapshot(requests), account: #require(requests.first).authority.recipientId)
    let rows = InboxOrdering.project(cache, freshness: .live).rows
    #expect(rows.map(\.id.stringValue) == newestFirst)
    let held = rows.first { $0.id.stringValue == entry.held }
    let shown = rows.filter { entry.shown.contains($0.id.stringValue) }
    #expect(InboxOrdering.position(of: held, in: shown) == entry.expected)
}
