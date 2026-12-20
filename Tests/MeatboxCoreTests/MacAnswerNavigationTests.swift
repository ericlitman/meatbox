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
        let expected: Navigation?

        init(
            _ name: String,
            _ destination: Destination,
            showing: String? = "direction",
            sameInbox: Bool = true,
            detached: Bool = false,
            expected: Navigation?
        ) {
            self.name = name
            self.destination = destination
            self.showing = showing
            self.sameInbox = sameInbox
            self.detached = detached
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
        case attachedRecord, detachedRecord, attachedInbox, detachedInbox

        func value() throws -> MacAnswerNavigation {
            switch self {
            case .attachedRecord: try .attachedReview(RequestId("record"))
            case .detachedRecord: try .detachedReview(RequestId("record"))
            case .attachedInbox: .attachedInbox
            case .detachedInbox: .detachedInbox
            }
        }
    }

    static let cases: [Case] = [
        Case("attached panel opens the next open request",
             .record, expected: .attachedRecord),
        Case("detached window opens the next open request",
             .record, detached: true, expected: .detachedRecord),
        Case("attached panel returns to the inbox after the last open request",
             .inbox, expected: .attachedInbox),
        Case("detached window shows the inbox after the last open request",
             .inbox, detached: true, expected: .detachedInbox),
        Case("correction stays on the receipt", .receipt, expected: nil),
        Case("detached correction stays on the receipt", .receipt, detached: true, expected: nil),
        Case("user moved to another request", .record, showing: "reply", expected: nil),
        Case("user moved to another request before the inbox return",
             .inbox, showing: "reply", detached: true, expected: nil),
        Case("panel closed before commit", .inbox, showing: nil, expected: nil),
        Case("account switched before commit", .record, sameInbox: false, expected: nil),
    ]

    @Test(arguments: cases)
    func routing(_ item: Case) throws {
        let answered = try RequestId("direction")
        let showing = try item.showing.map(RequestId.init)
        let actual = try item.destination.value().navigation(
            answered: answered, showing: showing, sameInbox: item.sameInbox,
            detached: item.detached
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
        #expect(navigation == (detached ? .detachedInbox : .attachedInbox))
    }

    @Test(arguments: [false, true])
    func correctingStaysOnReceipt(detached: Bool) throws {
        let navigation = try answering("direction", correcting: true, detached: detached)
        #expect(navigation == nil)
    }

    private func answering(
        _ answered: String, among ids: [String]? = nil, correcting: Bool = false, detached: Bool
    ) throws -> MacAnswerNavigation? {
        let (earlier, later) = try projections(ids: ids, answering: answered)
        let id = try RequestId(answered)
        return later.destination(afterAnswering: id, correcting: correcting, from: earlier)
            .navigation(answered: id, showing: id, sameInbox: true, detached: detached)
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
}
