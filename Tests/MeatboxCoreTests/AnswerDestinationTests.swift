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
}

extension AnswerDestinationTests {
    @Test func countedSuccessorsSkipSnoozedCardsAndExpiredSnoozesCount() throws {
        let all = try mixedRequests()
        let direction = try #require(all.first { $0.identity.requestId.stringValue == "direction" })
        let record = try #require(all.first { $0.identity.requestId.stringValue == "record" })
        let reply = try #require(all.first { $0.identity.requestId.stringValue == "reply" })
        let future = try Timestamp("2026-06-11T12:00:00Z").date
        let past = try Timestamp("2026-06-09T12:00:00Z").date

        #expect(try destination([direction, record, reply],
                                answering([direction, record, reply], id: "direction"),
                                answered: "direction",
                                laterMutation: { $0.snoozed[record.identity.requestId] = future })
                == .request(reply.identity.requestId))
        #expect(try destination([direction, record],
                                answering([direction, record], id: "direction"),
                                answered: "direction",
                                laterMutation: { $0.snoozed[record.identity.requestId] = future })
                == .inbox)
        #expect(try destination([direction, record],
                                answering([direction, record], id: "direction"),
                                answered: "direction",
                                laterMutation: { $0.snoozed[record.identity.requestId] = past })
                == .request(record.identity.requestId))
    }

    @Test func countedSuccessorsSkipMutedProjects() throws {
        let all = try mixedRequests()
        let direction = try #require(all.first { $0.identity.requestId.stringValue == "direction" })
        let record = try #require(all.first { $0.identity.requestId.stringValue == "record" })
        let storage = try #require(all.first { $0.identity.requestId.stringValue == "storage" })
        let later = try answering([direction, record, storage], id: "direction")
        #expect(try destination([direction, record, storage], later, answered: "direction",
                                laterMutation: { $0.muted = [record.identity.projectId] })
                == .request(storage.identity.requestId))
        #expect(try destination([direction, record],
                                answering([direction, record], id: "direction"),
                                answered: "direction",
                                laterMutation: { $0.muted = [record.identity.projectId] })
                == .inbox)
    }

    @Test func updateRequiredCardsAreNotCountedSuccessors() throws {
        let all = try mixedRequests()
        let direction = try #require(all.first { $0.identity.requestId.stringValue == "direction" })
        let reply = try #require(all.first { $0.identity.requestId.stringValue == "reply" })
        let record = try #require(all.first { $0.identity.requestId.stringValue == "record" })
        let updated = try altered(record, field: "requiredFeatures",
                                  value: .array([.string("future")]))
        let source = [direction, updated, reply]
        let later = try answering(source, id: "direction")
        #expect(try destination(source, later, answered: "direction") ==
            .request(reply.identity.requestId))
        let onlyUpdated = [direction, updated]
        #expect(try destination(onlyUpdated, answering(onlyUpdated, id: "direction"),
                                answered: "direction") == .inbox)
    }

    @Test func conflictCardsRemainCounted() throws {
        let all = try mixedRequests()
        let direction = try #require(all.first { $0.identity.requestId.stringValue == "direction" })
        let record = try #require(all.first { $0.identity.requestId.stringValue == "record" })
        let source = [direction, record]
        #expect(try destination(source, answering(source, id: "direction"),
                                answered: "direction",
                                laterMutation: {
                                    $0.conflicts[record.identity.requestId] = "stale_revision"
                                })
                == .request(record.identity.requestId))
    }

    @Test func remainingSearchMatchOpensBeforeUnfilteredOrder() throws {
        let source = try mixedRequests().filter {
            ["direction", "record", "storage"].contains($0.identity.requestId.stringValue)
        }
        let later = try answering(source, id: "direction")
        let unfiltered = try destination(source, later, answered: "direction")
        let match = source.first {
            unfiltered != .request($0.identity.requestId)
                && $0.identity.requestId.stringValue != "direction"
        }
        let next = try #require(match)
        var search = InboxFilter()
        search.search = next.presentation.question
        #expect(try destination(source, later, answered: "direction", filter: search)
            == .request(next.identity.requestId))
    }

    @Test func searchAndSectionFiltersFallBackToUnfilteredOrder() throws {
        let all = try mixedRequests()
        let direction = try #require(all.first { $0.identity.requestId.stringValue == "direction" })
        let record = try #require(all.first { $0.identity.requestId.stringValue == "record" })
        let source = [direction, record]
        let later = try answering(source, id: "direction")
        var search = InboxFilter()
        search.search = "Which direction"
        #expect(try destination(source, later, answered: "direction", filter: search)
            == .request(record.identity.requestId))
        var section = InboxFilter()
        section.section = .answered
        #expect(try destination(source, later, answered: "direction", filter: section)
            == .request(record.identity.requestId))
    }

    @Test func uncountedProjectRowsFallBackToAnotherProjectOrInbox() throws {
        let all = try mixedRequests()
        let direction = try #require(all.first { $0.identity.requestId.stringValue == "direction" })
        let storage = try #require(all.first { $0.identity.requestId.stringValue == "storage" })
        let record = try #require(all.first { $0.identity.requestId.stringValue == "record" })
        var filter = InboxFilter()
        filter.project = storage.identity.projectId
        let source = [direction, storage, record]
        let later = try answering(source, id: "direction")
        #expect(try destination(source, later, answered: "direction", filter: filter,
                                laterMutation: {
                                    $0.snoozed[storage.identity.requestId] = .distantFuture
                                })
                == .request(record.identity.requestId))
        let onlyProject = [direction, storage]
        #expect(try destination(onlyProject, answering(onlyProject, id: "direction"),
                                answered: "direction", filter: filter,
                                laterMutation: {
                                    $0.snoozed[storage.identity.requestId] = .distantFuture
                                })
                == .inbox)
    }

    @Test func answeredOutsideFilterUsesEarlierUnfilteredOrder() throws {
        let all = try mixedRequests()
        let direction = try #require(all.first { $0.identity.requestId.stringValue == "direction" })
        let record = try #require(all.first { $0.identity.requestId.stringValue == "record" })
        let reply = try #require(all.first { $0.identity.requestId.stringValue == "reply" })
        var filter = InboxFilter()
        filter.project = try ProjectId("missing")
        let source = [direction, record, reply]
        #expect(try destination(source, answering(source, id: "direction"),
                                answered: "direction", filter: filter)
                == .request(record.identity.requestId))
    }

    @Test func confirmedSettlementStillAdvances() throws {
        let all = try mixedRequests()
        let direction = try #require(all.first { $0.identity.requestId.stringValue == "direction" })
        let record = try #require(all.first { $0.identity.requestId.stringValue == "record" })
        let confirmed = direction.updating(.answered)
        #expect(try destination([direction, record], [confirmed, record], answered: "direction")
            == .request(record.identity.requestId))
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

    private func answering(_ requests: [DecisionRequest], id: String) throws -> [DecisionRequest] {
        let answered = try RequestId(id)
        return requests.map { request in
            request.identity.requestId == answered ? request.updating(.waitingForReply) : request
        }
    }

    private func destination(
        _ earlierRequests: [DecisionRequest], _ laterRequests: [DecisionRequest], answered: String,
        filter: InboxFilter = InboxFilter(),
        earlierMutation: (inout InboxCache) -> Void = { _ in },
        laterMutation: (inout InboxCache) -> Void = { _ in }
    ) throws -> AnswerDestination {
        let account = try #require(earlierRequests.first?.authority.recipientId)
        let now = try Timestamp("2026-06-10T12:00:00Z").date
        var earlierCache = InboxCache()
        try earlierCache.reset(snapshot(earlierRequests), account: account)
        earlierMutation(&earlierCache)
        var laterCache = InboxCache()
        try laterCache.reset(snapshot(laterRequests), account: account)
        laterMutation(&laterCache)
        let earlier = InboxOrdering.project(
            earlierCache,
            freshness: .live,
            filter: filter,
            now: now
        )
        let earlierUnfiltered = InboxOrdering.project(earlierCache, freshness: .live, now: now)
        let later = InboxOrdering.project(laterCache, freshness: .live, filter: filter, now: now)
        let laterUnfiltered = InboxOrdering.project(laterCache, freshness: .live, now: now)
        return try later.destination(afterAnswering: RequestId(answered), correcting: false,
                                     from: earlier, unfiltered: laterUnfiltered,
                                     earlierUnfiltered: earlierUnfiltered)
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
