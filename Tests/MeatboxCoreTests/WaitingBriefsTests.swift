import CryptoKit
import Foundation
@testable import MeatboxCore
import Testing

private let html = "text/html"
private let now = Date(timeIntervalSince1970: 1_780_000_000)

private struct Item: Sendable {
    var type = html
    var name = "brief"
    var size = 1
    var blindSafe = true
    var present = true

    var json: JSONValue {
        .object([
            "id": .string("\(name)-\(size)"), "mediaType": .string(type),
            "accessibleDescription": .string("Synthetic"), "blindSafe": .bool(blindSafe),
            "availability": .object(present ? [
                "kind": .string("present"), "digest": .string(Self.digest(name)),
                "byteSize": .number(Decimal(size)),
            ] : ["kind": .string("missing"), "reason": .string("gone")]),
        ])
    }

    static func digest(_ name: String) -> String {
        "sha256:" + SHA256.hash(data: Data(name.utf8)).hex
    }
}

private struct Card: Sendable {
    var state = RequestState.open
    var items = [Item()]
    var fixture = 1
    var minute = 0
    var expiresIn: TimeInterval?
    var features: [String] = []

    func request(_ index: Int) throws -> DecisionRequest {
        let stamp = Timestamp.init
        let updated = try stamp(now.addingTimeInterval(Double(minute - 60) * 60)
            .formatted(.iso8601))
        var request = try altered(mixedRequests()[fixture], field: "identity", key: "requestId",
                                  value: .string("card-\(index)"))
        request = try altered(request, field: "evidence", key: "attachments",
                              value: .array(items.map(\.json)))
        request = try altered(request, field: "requiredFeatures",
                              value: .array(features.map(JSONValue.string)))
        if let expiresIn {
            let expiry = now.addingTimeInterval(expiresIn).formatted(.iso8601)
            request = try altered(request, field: "revision", key: "expiresAt",
                                  value: .string(expiry))
        }
        return request.updating(state, updatedAt: updated)
    }
}

private struct BriefCase: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let cards: [Card]
    let expected: [String]
    let change: @Sendable (inout InboxCache, DecisionRequest) throws -> Void

    init(
        _ name: String, _ cards: Card..., expected: [String],
        change: @escaping @Sendable (inout InboxCache, DecisionRequest) throws -> Void = { _, _ in }
    ) {
        testDescription = name
        self.cards = cards
        self.expected = expected
        self.change = change
    }
}

private let states: [BriefCase] = [
    BriefCase("open", Card(), expected: ["brief"]),
    BriefCase("conflict", Card(), expected: ["brief"]) {
        $0.conflicts[$1.identity.requestId] = "stale_revision"
    },
    BriefCase("update", Card(features: ["future"]), expected: ["brief"]),
    BriefCase("muted", Card(), expected: ["brief"]) { $0.muted = [$1.identity.projectId] },
    BriefCase("snoozed", Card(), expected: ["brief"]) {
        $0.snoozed[$1.identity.requestId] = now.addingTimeInterval(60)
    },
    BriefCase("before expiry", Card(expiresIn: 1), expected: ["brief"]),
    BriefCase("past expiry", Card(expiresIn: 0), expected: []),
    BriefCase("pending answer", Card(), expected: []) {
        try $0.journal = [PendingSubmission(operation: .answer(.checked(.respond("Yes"),
                                                                        for: $1)))]
    },
] + [RequestState.waitingForReply, .answered, .expired, .cancelled, .superseded,
     .handledElsewhere, .staged, .reference].map { state in
    BriefCase(state.rawValue, Card(state: state), expected: [])
}

private let attachments: [BriefCase] = [
    BriefCase("charset", Card(items: [Item(type: "text/html; charset=utf-8")]),
              expected: ["brief"]),
    BriefCase("missing", Card(items: [Item(present: false)]), expected: []),
    BriefCase("blinded", Card(items: [Item(name: "safe"), Item(name: "unsafe", blindSafe: false)],
                              fixture: 5), expected: ["safe"]),
    BriefCase("not blinded", Card(items: [Item(blindSafe: false)]), expected: ["brief"]),
    BriefCase("newest first", Card(items: [Item(name: "old")], minute: 1),
              Card(items: [Item(name: "new"), Item(name: "next")], minute: 3),
              Card(items: [Item(name: "middle")], minute: 2),
              expected: ["new", "next", "middle", "old"]),
    BriefCase("shared brief", Card(items: [Item(name: "a"), Item(name: "b")], minute: 2),
              Card(items: [Item(name: "b"), Item(name: "c"), Item(name: "a")], minute: 1),
              expected: ["a", "b", "c"]),
    BriefCase("same digest, other size", Card(items: [Item(), Item(size: 2)]),
              expected: ["brief", "brief"]),
] + ["image/png", "audio/mpeg", "video/mp4", "text/plain"].map { type in
    BriefCase(type, Card(items: [Item(type: type)]), expected: [])
}

@Test(arguments: states + attachments)
private func waitingBriefs(_ entry: BriefCase) throws {
    let requests = try entry.cards.enumerated().map { try $1.request($0) }
    let first = try #require(requests.first)
    var cache = InboxCache()
    try cache.reset(snapshot(requests), account: first.authority.recipientId)
    try entry.change(&cache, first)
    #expect(cache.waitingBriefs(now: now).map(\.digest.stringValue)
        == entry.expected.map(Item.digest))
}
