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
    let request = try permissionWithOpaqueIds()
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
        #expect(detail.localFacts.contains("Action · \(spec.action)"))
        #expect(detail.localFacts.contains("Executor · \(spec.executorId)"))
        #expect(detail.localFacts.contains("If declined · \(spec.refusalOutcome)"))
        #expect(detail.localFacts.contains("Project · \(request.presentation.projectDisplay)"))
        #expect(detail.localFacts.contains("Expires \(approval.expiresAt.date.inboxTimestamp)"))
        let text = detail.localFacts.joined(separator: "\n")
        for raw in ["sha256:", "prj_", "req_", "batch_", approval.expiresAt.stringValue] {
            #expect(!text.contains(raw))
        }
        #expect(detail.localFacts.contains("Payer · \(spec.payer)"))
        #expect(detail.localFacts.contains("Vendor · \(spec.vendor)"))
    }
}

@Test func missingComparisonPairsHaveHumanLabels() throws {
    let request = try mixedRequests()[0]
    let answer = ChoiceAnswer(selectedChoiceId: "fast", replyText: nil, scopes: [], pins: nil,
                              candidateNotes: nil, flaggedPairIds: ["pair_missing"])
    let lines = AnswerPayload.choice(answer).lines(for: request)
    #expect(lines.last == "Flagged · Pair unavailable")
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

@Test func choiceReceiptsKeepEstimatesInRecommendedOrder() throws {
    let request = try mixedRequests()[0]
    let detail = try RequestDetailPresentation(record(request, choose("fast"), event: "chosen"),
                                               cache: InboxCache(),
                                               now: request.revision.receivedAt.date)
    #expect(detail.options.map(\.estimate) == [nil, "$18–36 · 2–3 hrs · loss of concept review"])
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
    let route = NotificationRoute.receipt(id, revision: 2, state: .cancelled)
    var stale = InboxCache()
    try stale.reset(snapshot([source.updating(.reference)]), account: source.authority.recipientId)
    #expect(route.confirmed(by: stale) == .unavailable(.refreshFailed))
    var current = InboxCache()
    try current.reset(snapshot([newer]), account: source.authority.recipientId)
    #expect(route.confirmed(by: current) == route)
    var sameRevision = InboxCache()
    try sameRevision.reset(snapshot([newer.updating(.reference)]),
                           account: source.authority.recipientId)
    #expect(route.confirmed(by: sameRevision) == .unavailable(.refreshFailed))
    let later = try altered(newer, field: "revision", key: "revision", value: .number(3))
        .updating(.expired)
    var advanced = InboxCache()
    try advanced.reset(snapshot([later]), account: source.authority.recipientId)
    #expect(route.confirmed(by: advanced) == route)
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

@Test func receiptKeepsTheOriginalRequestContext() throws {
    var original = try mixedRequests()[1]
    let copy = [("lead", "Lead"), ("summary", "Summary"), ("context", "Context"),
                ("whatWaits", "Release")]
    for (key, text) in copy {
        original = try altered(original, field: "presentation", key: key, value: .string(text))
    }
    let now = original.revision.receivedAt.date
    let answered = try record(original, .respond("Done"), event: "done")
    let detail = RequestDetailPresentation(answered, cache: InboxCache(), now: now)
    #expect(detail.overview == ["Lead", "Summary"])
    #expect(detail.context == "Context" && detail.whatWaits == "Release")
    let rewritten = try altered(answered, field: "presentation", key: "lead",
                                value: .string("Newer"))
    let newer = try altered(rewritten, field: "revision", key: "revision", value: .number(2))
    let later = RequestDetailPresentation(newer, cache: InboxCache(), revision: original, now: now)
    #expect(later.overview == ["Lead", "Summary"] && later.whatWaits == "Release")
}

@Test func blankBuildCheckNotesAreNotEdits() throws {
    let request = try mixedRequests()[7]
    let build = try buildAnswer(request)
    func answer(_ note: String?) -> AnswerPayload {
        .buildCheck(BuildAnswer(observedBuild: build.observedBuild, checks: build.checks.map {
            CheckResult(id: $0.id, result: $0.result, note: note, attachmentIds: $0.attachmentIds)
        }, disposition: build.disposition))
    }
    let checked = try record(request, answer(nil), event: "checked")
    #expect(!checked.changesAnswer(answer("")))
    #expect(!checked.changesAnswer(answer(" \n")))
    #expect(checked.changesAnswer(answer("Flickers")))
}

@Test func readOnlyReceiptsKeepSavedDraftsFromEveryRevision() throws {
    let source = try mixedRequests()[1]
    let id = source.identity.requestId
    let newer = try altered(source, field: "revision", key: "revision", value: .number(2))
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let drafts = DraftFileStore(account: AccountDirectory(root: root,
                                                          accountId: source.authority.recipientId))
    for request in [source, newer] {
        var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        draft.generalNote = "revision \(request.revision.revision)"
        try drafts.edit(draft)
    }
    try drafts.remember(source)
    func saved(_ request: DecisionRequest, _ cache: InboxCache = InboxCache()) -> [String] {
        RequestDetailPresentation(request, cache: cache, now: source.revision.receivedAt.date)
            .savedDrafts(for: request, drafts: drafts)
            .flatMap { ($0.request ?? request).recoveryLines($0.draft) }
    }
    #expect(saved(newer.updating(.cancelled)) == ["Note · revision 2", "Note · revision 1"])
    let answered = try record(newer, .respond("Sent"), event: "sent")
    #expect(saved(answered) == ["Note · revision 1"])
    var conflicted = InboxCache()
    try conflicted.reset(snapshot([answered]), account: source.authority.recipientId)
    conflicted.conflicts[id] = "answer_changed"
    #expect(saved(answered, conflicted) == ["Note · revision 2", "Note · revision 1"])
}

@Test func correctionNeverRetargetsAnUnseenWinningAnswer() async throws {
    let source = try mixedRequests()[1]
    let start = try #require(record(source, .respond("first"), event: "first").recordedAnswer)
    let winner = try record(source, .respond("other device"), event: "winner")
    let latest = try #require(winner.recordedAnswer)
    #expect(winner.replacedAnswer(since: start.eventId) == ["other device"])
    #expect(winner.replacedAnswer(since: latest.eventId) == nil)
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let engine = try SyncEngine(
        account: AccountDirectory(root: root, accountId: source.authority.recipientId),
        transport: ReplayTransport(snapshot([winner]))
    )
    try await engine.synchronize()
    let actions = InboxActionController(engine: engine)
    await #expect(throws: InboxError.self) {
        try await actions.submit(.respond("edited"), for: winner, correcting: start.eventId)
    }
    #expect(try await engine.current().0.journal.isEmpty)
    try await actions.submit(.respond("edited"), for: winner, correcting: latest.eventId)
    let queued = try await engine.current().0.journal.map(\.operation)
    guard case let .correct(change)? = queued.first else {
        Issue.record("expected a correction")
        return
    }
    #expect(change.supersedesEventId == latest.eventId)
}

@Test func sendLabelNamesTheByteExactChoice() throws {
    let request = try equivalentChoices()
    #expect(DecisionActionPresenter(request, choice: composed).primary == "Composed")
    #expect(DecisionActionPresenter(request, choice: decomposed).primary == "Decomposed")
}
