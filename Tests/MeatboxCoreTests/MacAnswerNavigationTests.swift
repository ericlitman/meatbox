import Foundation
@testable import MeatboxCore
import Testing

struct MacAnswerNavigationTests {
    struct Case: Sendable {
        let name: String
        let destination: Destination
        let showing: String?
        let sameInbox: Bool
        let detached: Bool
        let focused: Bool
        let connected: Bool
        let expected: Navigation?

        init(
            _ name: String,
            _ destination: Destination,
            showing: String? = "direction",
            sameInbox: Bool = true,
            detached: Bool = false,
            focused: Bool = true,
            connected: Bool = true,
            expected: Navigation?
        ) {
            self.name = name
            self.destination = destination
            self.showing = showing
            self.sameInbox = sameInbox
            self.detached = detached
            self.focused = focused
            self.connected = connected
            self.expected = expected
        }
    }

    enum Destination: Sendable {
        case receipt, record, inbox

        func value() throws -> AnswerDestination {
            switch self {
            case .receipt: .receipt
            case .record: try .request(RequestId("record"))
            case .inbox: .inbox
            }
        }
    }

    enum Navigation: Sendable {
        case attachedRecord, detachedRecord, attachedInbox, detachedInbox, closeAttached

        func value() throws -> MacAnswerNavigation {
            switch self {
            case .attachedRecord: try .attachedReview(RequestId("record"))
            case .detachedRecord: try .detachedReview(RequestId("record"))
            case .attachedInbox: .attachedInbox
            case .detachedInbox: .detachedInbox
            case .closeAttached: .closeAttached
            }
        }
    }

    static let cases: [Case] = [
        Case("attached panel opens the next open request",
             .record, expected: .attachedRecord),
        Case("detached window opens the next open request",
             .record, detached: true, expected: .detachedRecord),
        Case("attached panel closes after the last open request",
             .inbox, expected: .closeAttached),
        Case("attached panel stays in the inbox after the last request offline",
             .inbox, connected: false, expected: .attachedInbox),
        Case("attached panel opens the next request offline",
             .record, connected: false, expected: .attachedRecord),
        Case("detached window shows the inbox after the last open request",
             .inbox, detached: true, expected: .detachedInbox),
        Case("detached window shows the inbox after the last request offline",
             .inbox, detached: true, connected: false, expected: .detachedInbox),
        Case("correction stays on the receipt", .receipt, expected: nil),
        Case("detached correction stays on the receipt", .receipt, detached: true, expected: nil),
        Case("user moved to another request", .record, showing: "reply", expected: nil),
        Case("user moved to another request before the inbox return",
             .inbox, showing: "reply", detached: true, expected: nil),
        Case("panel closed before commit", .inbox, showing: nil, expected: nil),
        Case("account switched before commit", .record, sameInbox: false, expected: nil),
        Case("attached panel stays while another window has focus",
             .record, focused: false, expected: nil),
        Case("attached panel stays on the receipt while another window has focus",
             .inbox, focused: false, expected: nil),
        Case("detached window advances in place while another window has focus",
             .record, detached: true, focused: false, expected: .detachedRecord),
        Case("detached window returns to the inbox while another window has focus",
             .inbox, detached: true, focused: false, expected: .detachedInbox),
    ]

    @Test(arguments: cases)
    func routing(_ item: Case) throws {
        let answered = try RequestId("direction")
        let showing = try item.showing.map(RequestId.init)
        let actual = try item.destination.value().navigation(
            answered: answered, showing: showing, sameInbox: item.sameInbox,
            detached: item.detached, focused: item.focused, connected: item.connected
        )
        #expect(try actual == item.expected?.value(), "\(item.name)")
    }

    @Test(arguments: [false, true])
    func answeringAdvancesToNextOpenRequest(detached: Bool) throws {
        let navigation = try answering("direction", detached: detached)
        let next = try RequestId("record")
        #expect(navigation == (detached ? .detachedReview(next) : .attachedReview(next)))
    }

    @Test(arguments: [false, true])
    func answeringLastOpenRequestReturnsToInbox(detached: Bool) throws {
        let navigation = try answering("reply", among: ["reply", "notes"], detached: detached)
        #expect(navigation == (detached ? .detachedInbox : .closeAttached))
    }

    @Test(arguments: [false, true])
    func correctingStaysOnReceipt(detached: Bool) throws {
        let navigation = try answering("direction", correcting: true, detached: detached)
        #expect(navigation == nil)
    }

    @Test func uncountedExhaustionRoutesByConnectionAndAttachment() throws {
        let all = try mixedRequests()
        let direction = try #require(all.first { $0.identity.requestId.stringValue == "direction" })
        let record = try #require(all.first { $0.identity.requestId.stringValue == "record" })
        let storage = try #require(all.first { $0.identity.requestId.stringValue == "storage" })
        let updated = try altered(record, field: "requiredFeatures",
                                  value: .array([.string("future")]))
        let cases: [(String, [DecisionRequest], (inout InboxCache) -> Void)] = [
            ("snoozed", [direction, record], { $0.snoozed[record.identity.requestId] = .distantFuture }),
            ("muted", [direction, record], { $0.muted = [record.identity.projectId] }),
            ("update", [direction, updated], { _ in }),
            ("snoozed other project", [direction, storage],
             { $0.snoozed[storage.identity.requestId] = .distantFuture }),
        ]
        for (name, source, mutation) in cases {
            let destination = try exhaustedDestination(source, mutation: mutation)
            #expect(destination == .inbox, "\(name)")
            #expect(destination.navigation(answered: try RequestId("direction"), showing: try RequestId("direction"),
                                          sameInbox: true, detached: false, focused: true, connected: true)
                == .closeAttached, "\(name)")
            #expect(destination.navigation(answered: try RequestId("direction"), showing: try RequestId("direction"),
                                          sameInbox: true, detached: false, focused: true, connected: false)
                == .attachedInbox, "\(name)")
            #expect(destination.navigation(answered: try RequestId("direction"), showing: try RequestId("direction"),
                                          sameInbox: true, detached: true, focused: true, connected: true)
                == .detachedInbox, "\(name)")
        }
    }

    @Test func unfocusedAttachedOfflineExhaustionDoesNotNavigate() throws {
        let all = try mixedRequests()
        let direction = try #require(all.first { $0.identity.requestId.stringValue == "direction" })
        let record = try #require(all.first { $0.identity.requestId.stringValue == "record" })
        let destination = try exhaustedDestination(
            [direction, record],
            mutation: { $0.snoozed[record.identity.requestId] = .distantFuture }
        )
        #expect(destination.navigation(answered: try RequestId("direction"), showing: try RequestId("direction"),
                                      sameInbox: true, detached: false, focused: false, connected: false) == nil)
    }

    private func answering(
        _ answered: String, among ids: [String]? = nil, correcting: Bool = false, detached: Bool
    ) throws -> MacAnswerNavigation? {
        let (earlier, later) = try projections(ids: ids, answering: answered)
        let id = try RequestId(answered)
        let (earlierUnfiltered, laterUnfiltered) = (earlier, later)
        return later.destination(
            afterAnswering: id, correcting: correcting, from: earlier,
            unfiltered: laterUnfiltered, earlierUnfiltered: earlierUnfiltered
        ).navigation(
            answered: id, showing: id, sameInbox: true, detached: detached, focused: true,
            connected: true
        )
    }

    private func projections(
        ids: [String]?, answering answered: String
    ) throws -> (InboxProjection, InboxProjection) {
        let all = try mixedRequests()
        let selected = ids.map { ids in
            all.filter { ids.contains($0.identity.requestId.stringValue) }
        } ?? all
        let account = try #require(selected.first?.authority.recipientId)
        let now = try Timestamp("2026-06-10T12:00:00Z").date
        var earlierCache = InboxCache()
        try earlierCache.reset(snapshot(selected), account: account)
        let later = selected.map { request in
            request.identity.requestId.stringValue == answered
                ? request.updating(.waitingForReply) : request
        }
        var laterCache = InboxCache()
        try laterCache.reset(snapshot(later), account: account)
        return (
            InboxOrdering.project(earlierCache, freshness: .live, filter: InboxFilter(), now: now),
            InboxOrdering.project(laterCache, freshness: .live, filter: InboxFilter(), now: now)
        )
    }

    private func exhaustedDestination(
        _ source: [DecisionRequest], mutation: (inout InboxCache) -> Void
    ) throws -> AnswerDestination {
        let account = try #require(source.first?.authority.recipientId)
        let now = try Timestamp("2026-06-10T12:00:00Z").date
        var earlierCache = InboxCache()
        try earlierCache.reset(snapshot(source), account: account)
        var laterCache = InboxCache()
        let laterRequests = source.map { request in
            request.identity.requestId.stringValue == "direction"
                ? request.updating(.waitingForReply) : request
        }
        try laterCache.reset(snapshot(laterRequests), account: account)
        mutation(&laterCache)
        let earlier = InboxOrdering.project(earlierCache, freshness: .live, now: now)
        let earlierUnfiltered = earlier
        let later = InboxOrdering.project(laterCache, freshness: .live, now: now)
        return later.destination(afterAnswering: try RequestId("direction"), correcting: false,
                                 from: earlier, unfiltered: later,
                                 earlierUnfiltered: earlierUnfiltered)
    }
}
