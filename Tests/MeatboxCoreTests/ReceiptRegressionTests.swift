import Foundation
@testable import MeatboxCore
import Testing

private let composed = "caf\u{e9}"
private let decomposed = "cafe\u{301}"

private func record(
    _ request: DecisionRequest, _ answer: AnswerPayload, event: String
) throws -> DecisionRequest {
    let submission = try AnswerSubmission(requestId: request.identity.requestId,
                                          baseRevision: request.revision.revision,
                                          idempotencyKey: IdempotencyKey(event),
                                          answer: answer)
    let record = try AnswerRecord(eventId: EventId(event),
                                  answeredAt: request.revision.updatedAt, submission: submission)
    return request.updating(.answered, outcome: .answered(record))
}

private func equivalentChoices() throws -> DecisionRequest {
    let source = try mixedRequests()[0]
    guard case let .array(existing)? = try JSONValue(encoding: source)["interaction"]?["choices"]
    else { throw ContractError.invalid("choices") }
    let added = [(composed, "Composed"), (decomposed, "Decomposed")].map {
        JSONValue.object(["id": .string($0.0), "label": .string($0.1),
                          "effect": .string("Effect"), "attachmentIds": .array([])])
    }
    let choices = try altered(source, field: "interaction", key: "choices",
                              value: .array(existing + added))
    return try altered(choices, field: "interaction", key: "optionalScopes",
                       value: .array([.string(composed), .string(decomposed)]))
}

private func choose(_ id: String?, scopes: [String] = []) -> AnswerPayload {
    .choice(ChoiceAnswer(selectedChoiceId: id, customResponse: nil, scopes: scopes))
}

@Test func unconfirmedPermissionIsNeverShownAsAuthorized() throws {
    let request = try mixedRequests()[3]
    guard case let .permission(spec) = request.interaction else { throw InboxError.invalidMedia }
    let approval = try Approval(batchId: spec.batchId, batchRevision: spec.batchRevision,
                                batchDigest: spec.batchDigest, totalCap: spec.totalCap,
                                expiresAt: #require(request.revision.expiresAt))
    let attempts: [(GrantDecision, String)] = [
        (.approve(approval), "Authorization not confirmed · "), (.decline, "Decline not confirmed"),
    ]
    for (decision, attempt) in attempts {
        let submission = try AnswerSubmission(requestId: request.identity.requestId,
                                              baseRevision: request.revision.revision,
                                              idempotencyKey: IdempotencyKey("attempt"),
                                              answer: .permission(PermissionAnswer(
                                                  decision: decision
                                              )))
        var cache = InboxCache()
        cache.journal = [PendingSubmission(operation: .answer(submission))]
        let detail = RequestDetailPresentation(request, cache: cache,
                                               now: request.revision.receivedAt.date)
        #expect(detail.status == .confirmation && detail.record == nil)
        #expect(!detail.localFacts.contains { $0.hasPrefix("Authorized") || $0 == "Declined" })
        #expect(detail.localFacts.last == "Confirmation uncertain. Refresh before trying again.")
        #expect(detail.localFacts.first?.hasPrefix(attempt) == true)
    }
}

@Test func byteDistinctScopesAndChoicesAreChanges() throws {
    let request = try equivalentChoices()
    let recorded = try record(request, choose(decomposed, scopes: [composed]), event: "first")
    #expect(recorded.changesAnswer(choose(decomposed, scopes: [decomposed])))
    #expect(recorded.changesAnswer(choose(composed, scopes: [composed])))
    #expect(!recorded.changesAnswer(choose(decomposed, scopes: [composed])))
    #expect(InboxActionController.issues(for: choose(decomposed, scopes: [decomposed]),
                                         request: recorded, correcting: true).isEmpty)
    let detail = RequestDetailPresentation(recorded, cache: InboxCache(),
                                           now: request.revision.receivedAt.date)
    #expect(detail.facts.first == "Decomposed")
    #expect(detail.options.filter(\.selected).map(\.label) == ["Decomposed"])
    #expect(recorded.updateTitle(choose(decomposed)) == "Update answer · Decomposed")
    #expect(recorded.updateTitle(choose(composed)) == "Update answer · Composed")
    #expect(recorded.searchableAnswer == ["Decomposed"])
}

@Test func studyItemsMatchByExactBytes() throws {
    let source = try mixedRequests()[6]
    guard case let .array(items)? = try JSONValue(encoding: source)["interaction"]?["items"],
          case var .object(first) = items[0], case var .object(second) = items[1]
    else { throw ContractError.invalid("items") }
    first["id"] = .string(composed)
    second["id"] = .string(decomposed)
    let request = try altered(source, field: "interaction", key: "items",
                              value: .array([.object(first), .object(second)] + items.dropFirst(2)))
    guard case let .rate(spec) = request.interaction else { throw InboxError.invalidMedia }
    let ratings = [Rating(itemId: decomposed, evaluation: .rated(Score(valueId: spec.scale[0].id)))]
    let answer = AnswerPayload.rate(RateAnswer(result: .complete(Ratings(ratings: ratings))))
    let detail = try RequestDetailPresentation(record(request, answer, event: "rated"),
                                               cache: InboxCache(),
                                               now: request.revision.receivedAt.date)
    #expect(detail.facts == ["\(request.receiptSamples[1].label) · \(spec.scale[0].label)"])
}

@Test func choiceReceiptsKeepEstimatesAndDisclosure() throws {
    let request = try mixedRequests()[0]
    let detail = try RequestDetailPresentation(record(request, choose("fast"), event: "chosen"),
                                               cache: InboxCache(),
                                               now: request.revision.receivedAt.date)
    #expect(detail.options.map(\.estimate) == ["$18–36 · 2–3 hrs · loss of concept review", nil])
    #expect(detail.disclosure == "Direction only — authorizes $0.00")
}

@Test func reopeningAStudyCorrectionNeedsAnEdit() throws {
    let requests = try mixedRequests()
    let rank = try rankAnswer(requests[5])
    let notes = RankAnswer(result: rank.result, itemNotes: nil)
    let ranked = try record(requests[5], .rank(notes), event: "ranked")
    guard case let .complete(order) = rank.result else { throw InboxError.invalidMedia }
    let reversed = RankingResult.complete(Rankings(rankings: order.rankings.reversed()))
    #expect(!ranked.changesAnswer(.rank(RankAnswer(result: reversed, itemNotes: []))))
    #expect(ranked.changesAnswer(.rank(rank)))

    guard case let .rate(spec) = requests[6].interaction else { throw InboxError.invalidMedia }
    let ratings = spec.items.map {
        Rating(itemId: $0.id, evaluation: .rated(Score(valueId: spec.scale[0].id)))
    }
    let rated = try record(requests[6], .rate(RateAnswer(result: .complete(Ratings(
        ratings: ratings
    )))), event: "rated")
    let backwards = RateAnswer(result: .complete(Ratings(ratings: ratings.reversed())),
                               itemNotes: [])
    #expect(!rated.changesAnswer(.rate(backwards)))
    var edited = ratings
    edited[0] = Rating(itemId: ratings[0].itemId, evaluation: .rated(Score(valueId: "soft")))
    #expect(rated.changesAnswer(.rate(RateAnswer(result: .complete(Ratings(ratings: edited))))))

    let build = try buildAnswer(requests[7])
    let second = CheckResult(id: "later", result: .later, note: nil, attachmentIds: [])
    let checked = try record(requests[7], .buildCheck(BuildAnswer(
        observedBuild: build.observedBuild, checks: build.checks + [second],
        disposition: build.disposition
    )), event: "checked")
    #expect(!checked.changesAnswer(.buildCheck(BuildAnswer(
        observedBuild: build.observedBuild, checks: [second] + build.checks,
        disposition: build.disposition
    ))))

    let subset = try record(requests[4], .subset(SubsetAnswer(selectedItemIds: ["a", "b"],
                                                              permittedAction: .recheck)),
                            event: "picked")
    #expect(!subset.changesAnswer(.subset(SubsetAnswer(selectedItemIds: ["b", "a"],
                                                       permittedAction: .recheck))))
}

@Test func notificationReceiptKeepsTheVerifiedRevision() throws {
    let source = try mixedRequests()[1]
    let id = source.identity.requestId
    let newer = try altered(source, field: "revision", key: "revision", value: .number(2))
        .updating(.cancelled)
    let route = NotificationRoute.receipt(id, revision: 2)
    var stale = InboxCache()
    try stale.reset(snapshot([source.updating(.reference)]), account: source.authority.recipientId)
    #expect(route.confirmed(by: stale) == .unavailable(.refreshFailed))
    var current = InboxCache()
    try current.reset(snapshot([newer]), account: source.authority.recipientId)
    #expect(route.confirmed(by: current) == route)
}

@Test func correctionStaysOpenUntilTheServerCommitsIt() throws {
    let source = try mixedRequests()[1]
    let id = source.identity.requestId
    let first = try record(source, .respond("first"), event: "first")
    let start = try #require(first.recordedAnswer)
    let account = source.authority.recipientId
    var cache = InboxCache()
    try cache.reset(snapshot([first]), account: account)
    let edited = try AnswerSubmission(requestId: id, baseRevision: source.revision.revision,
                                      idempotencyKey: IdempotencyKey("edit"),
                                      answer: .respond("edited"))
    let pending = PendingSubmission(operation: .correct(AnswerCorrection(
        supersedesEventId: start.eventId, submission: edited
    )))
    cache.journal = [pending]
    #expect(cache.keepsCorrection(of: id, from: start.eventId))
    cache.reject(pending, code: "invalid_request", winner: nil)
    #expect(cache.keepsCorrection(of: id, from: start.eventId))
    let winner = try #require(record(source, .respond("other device"), event: "winner")
        .recordedAnswer)
    cache.journal = [pending]
    cache.reject(pending, code: "answer_changed", winner: .answered(winner))
    #expect(cache.keepsCorrection(of: id, from: start.eventId))
    #expect(RequestDetailPresentation(cache.requests[id] ?? source, cache: cache)
        .conflict == "answer_changed")
    cache.conflicts[id] = nil
    #expect(cache.keepsCorrection(of: id, from: winner.eventId))
    try cache.reset(snapshot([record(source, .respond("edited"), event: "committed")]),
                    account: account)
    #expect(!cache.keepsCorrection(of: id, from: winner.eventId))
    #expect(!cache.keepsCorrection(of: id, from: nil))
}

@Test func replacementStaysReachableAfterItChanges() async throws {
    let source = try mixedRequests()[1].updating(.superseded)
    let account = source.authority.recipientId
    let next = try altered(source.updating(.open), field: "identity", key: "requestId",
                           value: .string("next"))
    let server = PushFixture(snapshot([source, next]), account: account)
    await server.update(snapshot([source, next]), replacement: next.identity.requestId)
    var cache = InboxCache()
    try cache.reset(snapshot([source, next]), account: account)
    let before = try await NotificationRouteResolver.replacement(for: source, cache: cache,
                                                                 transport: server)
    let answered = try record(next, .respond("answered elsewhere"), event: "elsewhere")
    try cache.reset(snapshot([source, answered], cursor: 2), account: account)
    let after = try await NotificationRouteResolver.replacement(for: source, cache: cache,
                                                                transport: server)
    #expect(before?.identity.requestId == after?.identity.requestId)
    #expect(after == answered && before != answered)
}

@Test func mutedReferenceProjectCanBeUnmutedFromItsReceipt() async throws {
    let reference = try mixedRequests()[2].updating(.reference)
    let detail = RequestDetailPresentation(reference, cache: InboxCache())
    #expect(!detail.status.editable && detail.status.section == .reference)
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let engine = try SyncEngine(
        account: AccountDirectory(root: root, accountId: reference.authority.recipientId),
        transport: ReplayTransport(snapshot([reference]))
    )
    let actions = InboxActionController(engine: engine)
    let project = reference.identity.projectId
    try await actions.mute(project, muted: true)
    #expect(try await engine.current().0.muted.contains(project))
    try await actions.mute(project, muted: false)
    #expect(try await !engine.current().0.muted.contains(project))
}
