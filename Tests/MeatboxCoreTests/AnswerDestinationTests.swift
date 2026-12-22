import Foundation
@testable import MeatboxCore
import Testing

struct AnswerDestinationTests {
    enum Settlement: Sendable {
        case waitingForReply
        case pendingJournal
    }

    enum Expected: Sendable {
        case receipt
        case request(String)
        case inbox

        func destination() throws -> AnswerDestination {
            switch self {
            case .receipt: .receipt
            case let .request(id): try .request(RequestId(id))
            case .inbox: .inbox
            }
        }
    }

    struct Case: Sendable {
        let name: String
        let ids: [String]?
        let earlierProject: String?
        let project: String?
        let kind: InteractionKind?
        let answered: String
        let settlement: Settlement
        let alsoClosed: [String]
        let correcting: Bool
        let expected: Expected

        init(
            _ name: String,
            ids: [String]? = nil,
            earlierProject: String? = nil,
            project: String? = nil,
            kind: InteractionKind? = nil,
            answered: String,
            settlement: Settlement = .waitingForReply,
            alsoClosed: [String] = [],
            correcting: Bool = false,
            expected: Expected
        ) {
            self.name = name
            self.ids = ids
            self.earlierProject = earlierProject
            self.project = project
            self.kind = kind
            self.answered = answered
            self.settlement = settlement
            self.alsoClosed = alsoClosed
            self.correcting = correcting
            self.expected = expected
        }
    }

    struct Projections {
        let earlier: InboxProjection
        let earlierUnfiltered: InboxProjection
        let later: InboxProjection
        let laterUnfiltered: InboxProjection
    }

    static let cases: [Case] = [
        Case("advances to next open request",
             answered: "direction",
             expected: .request("record")),
        Case("advances when local journal marks request pending",
             answered: "reply",
             settlement: .pendingJournal,
             expected: .request("storage")),
        Case("wraps to first remaining when last open request is answered",
             answered: "verify",
             expected: .request("clips")),
        Case("returns to inbox when no other open request remains",
             ids: ["reply", "notes"],
             answered: "reply",
             expected: .inbox),
        Case("project filter advances within matching project",
             project: "harbor",
             answered: "storage",
             expected: .request("verify")),
        Case("project filter returns to inbox when no matching request remains",
             project: "harbor",
             answered: "storage",
             alsoClosed: ["verify"],
             expected: .request("study")),
        Case("kind filter limits candidates to matching kind",
             kind: .choice,
             answered: "direction",
             expected: .request("record")),
        Case("correcting stays on receipt even with open requests remaining",
             answered: "direction",
             correcting: true,
             expected: .receipt),
        Case("falls back to first remaining when answered id is missing from earlier order",
             earlierProject: "harbor",
             answered: "direction",
             expected: .request("clips")),
        Case("skips successor that closed between projections",
             answered: "direction",
             alsoClosed: ["record"],
             expected: .request("reply")),
    ]

    @Test(arguments: cases)
    func destination(_ item: Case) throws {
        let projections = try projections(for: item)
        let answeredId = try RequestId(item.answered)
        let actual = projections.later.destination(
            afterAnswering: answeredId, correcting: item.correcting, from: projections.earlier,
            unfiltered: projections.laterUnfiltered,
            earlierUnfiltered: projections.earlierUnfiltered
        )
        let expected = try item.expected.destination()
        #expect(actual == expected, "\(item.name)")
    }

    private func projections(for item: Case) throws -> Projections {
        let all = try mixedRequests()
        let selected = if let ids = item.ids {
            all.filter { ids.contains($0.identity.requestId.stringValue) }
        } else {
            all
        }
        let source = item.ids == nil ? all : selected
        let account = try #require(source.first?.authority.recipientId)
        let now = try Timestamp("2026-06-10T12:00:00Z").date
        let filter = try makeFilter(project: item.project, kind: item.kind)
        let earlierFilter = if let earlierProject = item.earlierProject {
            try makeFilter(project: earlierProject, kind: item.kind)
        } else {
            filter
        }

        var earlierCache = InboxCache()
        try earlierCache.reset(snapshot(source), account: account)
        let earlier = InboxOrdering.project(
            earlierCache, freshness: .live, filter: earlierFilter, now: now
        )
        let earlierUnfiltered = InboxOrdering.project(earlierCache, freshness: .live, now: now)

        var laterRequests = source
        var pending: [PendingSubmission] = []
        let answeredId = try RequestId(item.answered)
        for index in laterRequests.indices {
            let currentId = laterRequests[index].identity.requestId
            if currentId == answeredId {
                switch item.settlement {
                case .waitingForReply:
                    laterRequests[index] = laterRequests[index].updating(.waitingForReply)
                case .pendingJournal:
                    let submission = try AnswerSubmission.checked(
                        .respond("ok"), for: laterRequests[index]
                    )
                    pending.append(PendingSubmission(operation: .answer(submission)))
                }
            } else if item.alsoClosed.contains(currentId.stringValue) {
                laterRequests[index] = laterRequests[index].updating(.handledElsewhere)
            }
        }

        var laterCache = InboxCache()
        try laterCache.reset(snapshot(laterRequests), account: account)
        laterCache.journal = pending
        let later = InboxOrdering.project(
            laterCache, freshness: .live, filter: filter, now: now
        )
        let laterUnfiltered = InboxOrdering.project(laterCache, freshness: .live, now: now)
        return Projections(earlier: earlier, earlierUnfiltered: earlierUnfiltered,
                           later: later, laterUnfiltered: laterUnfiltered)
    }

    private func makeFilter(project: String?, kind: InteractionKind?) throws -> InboxFilter {
        var filter = InboxFilter()
        if let project {
            filter.project = try ProjectId(project)
        }
        filter.kind = kind
        return filter
    }
}
