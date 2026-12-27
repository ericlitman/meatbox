import Foundation
@testable import MeatboxCore
import Testing

private func request(_ index: Int) throws -> DecisionRequest {
    try mixedRequests()[index]
}

func answered(
    _ request: DecisionRequest, _ answer: AnswerPayload
) throws -> DecisionRequest {
    let submission = try AnswerSubmission(requestId: request.identity.requestId,
                                          baseRevision: request.revision.revision,
                                          idempotencyKey: IdempotencyKey("recorded"),
                                          answer: answer)
    let record = try AnswerRecord(eventId: EventId("recorded"),
                                  answeredAt: request.revision.updatedAt, submission: submission)
    return request.updating(.answered, outcome: .answered(record))
}

private func blank(_ request: DecisionRequest) -> DraftDocument {
    DraftDocument(request: request, updatedAt: request.revision.updatedAt)
}

func rankAnswer(_ request: DecisionRequest) throws -> RankAnswer {
    guard case let .rank(spec) = request.interaction else { throw InboxError.invalidMedia }
    var engine = try BlindStudyEngine(spec: spec, evidence: request.evidence,
                                      document: blank(request))
    for index in spec.sets.indices {
        engine.go(to: index)
        for variant in engine.current.variants {
            engine.pick(variant.id, as: engine.nextPlace ?? 0)
        }
    }
    var document = engine.document
    let item = spec.sets[0].variants[0]
    document.addNote("Clipped intro", at: PlayheadAnchor(item: item, playheadMs: 1200))
    engine = try BlindStudyEngine(spec: spec, evidence: request.evidence, document: document)
    return try #require(engine.answer())
}

func rateAnswer(_ request: DecisionRequest) throws -> RateAnswer {
    guard case let .rate(spec) = request.interaction else { throw InboxError.invalidMedia }
    var engine = MediaReviewEngine(spec: spec, document: blank(request))
    let value = try #require(spec.scale.first)
    engine.rate(spec.items[0], value: value)
    return try #require(engine.answer(earlyStop: "Stopped after one clip"))
}

func buildAnswer(_ request: DecisionRequest) throws -> BuildAnswer {
    guard case let .buildCheck(spec) = request.interaction else { throw InboxError.invalidMedia }
    var engine = DeviceCheckEngine(spec: spec, document: blank(request))
    engine.observe("12.4")
    let shot = try ContentDigest("sha256:" + String(repeating: "ab", count: 32))
    let check = try #require(spec.checks.first).id
    for item in spec.checks {
        engine.mark(item.id, .pass, on: "12.4")
    }
    engine.note("Map loads", for: check, on: "12.4")
    engine.screenshot(PresentMedia(digest: shot, byteSize: MediaCount(milliseconds: 4)),
                      for: check, on: "12.4")
    try engine.uploaded(AttachmentId(shot.stringValue), digest: shot, build: "12.4", check: check)
    return try #require(engine.answer(.approved))
}

@MainActor @Test func correctionStartsFromTheRecordedStudyAnswer() throws {
    let rank = try request(5)
    let rankAnswer = try rankAnswer(rank)
    let ranked = try DraftSession(correcting: answered(rank, .rank(rankAnswer)))
    guard case let .rank(rankSpec) = rank.interaction else { throw InboxError.invalidMedia }
    let rankEngine = try BlindStudyEngine(spec: rankSpec, evidence: rank.evidence,
                                          document: ranked.document)
    #expect(rankEngine.answer() == rankAnswer)

    let rate = try request(6)
    let rateAnswer = try rateAnswer(rate)
    let rated = try DraftSession(correcting: answered(rate, .rate(rateAnswer)))
    guard case let .rate(rateSpec) = rate.interaction else { throw InboxError.invalidMedia }
    let rateEngine = MediaReviewEngine(spec: rateSpec, document: rated.document)
    #expect(rateEngine.answer(earlyStop: rateEngine.feedback) == rateAnswer)

    let build = try request(7)
    let buildAnswer = try buildAnswer(build)
    let checked = try DraftSession(correcting: answered(build, .buildCheck(buildAnswer)))
    guard case let .buildCheck(buildSpec) = build.interaction else {
        throw InboxError.invalidMedia
    }
    let buildEngine = DeviceCheckEngine(spec: buildSpec, document: checked.document)
    #expect(buildEngine.answer(.approved) == buildAnswer)
}

@MainActor @Test func buildCheckCorrectionKeepsEveryRecordedScreenshot() throws {
    let build = try request(7)
    let recorded = try buildAnswer(build)
    let ids = try ["ab", "cd", "ef"].map {
        try AttachmentId("sha256:" + String(repeating: $0, count: 32))
    }
    let checks = recorded.checks.enumerated().map { index, check in
        CheckResult(id: check.id, result: check.result, note: check.note,
                    attachmentIds: index == 0 ? ids : check.attachmentIds)
    }
    let answer = BuildAnswer(observedBuild: recorded.observedBuild, checks: checks,
                             disposition: recorded.disposition)
    let session = try DraftSession(correcting: answered(build, .buildCheck(answer)))
    guard case let .buildCheck(spec) = build.interaction else { throw InboxError.invalidMedia }
    let engine = DeviceCheckEngine(spec: spec, document: session.document)
    #expect(engine.answer(.approved) == answer)
}

@MainActor @Test func cancelledCorrectionLeavesTheSavedDraftUntouched() async throws {
    let build = try request(7)
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DraftFileStore(account: AccountDirectory(root: root,
                                                         accountId: build.authority.recipientId))
    let correcting = try answered(build, .buildCheck(buildAnswer(build)))
    let session = try DraftSession(correcting: correcting)
    session.update { $0.observedBuild = "13.0" }
    await session.flush()
    #expect(session.document.observedBuild == "13.0")
    #expect(try store.load(build.identity.requestId, revision: build.revision.revision) == nil)
}

@Test func correctionPreflightRejectsAnUnchangedRanking() throws {
    let rank = try request(5)
    let answer = try AnswerPayload.rank(rankAnswer(rank))
    let recorded = try answered(rank, answer)
    #expect(!InboxActionController.issues(for: answer, request: recorded, correcting: false)
        .isEmpty)
    #expect(!InboxActionController.issues(for: answer, request: recorded, correcting: true)
        .isEmpty)
}

@MainActor @Test func visualCorrectionKeepsRecordedAnnotations() throws {
    let choice = try request(0)
    guard case let .choice(spec) = choice.interaction else { throw InboxError.invalidMedia }
    let option = try #require(spec.choices.last).id
    let digest = try ContentDigest("sha256:" + String(repeating: "cd", count: 32))
    let pin = try AnchoredPin(number: 3, candidateId: option, attachmentId: AttachmentId("shot"),
                              attachmentDigest: digest, point: NormalizedPoint(x: 0.2, y: 0.4),
                              frameMs: nil, note: "Seam")
    let note = CandidateNote(candidateId: option, attachmentDigest: digest, text: "Keep trim")
    let answer = ChoiceAnswer(selectedChoiceId: option, customResponse: nil,
                              scopes: Array(spec.optionalScopes.prefix(1)),
                              pins: [pin], candidateNotes: [note], flaggedPairIds: ["pair"])
    let session = try DraftSession(correcting: answered(choice, .choice(answer)))
    let draft = try #require(session.document.visualDraft)
    #expect(draft == VisualDraft(selectedChoiceId: option, customResponse: "",
                                 scopes: answer.scopes, pins: [pin], candidateNotes: [note],
                                 flaggedPairIds: ["pair"]))
}

@MainActor @Test func ordinaryChoiceCorrectionKeepsRecordedAnnotations() throws {
    let choice = try request(0)
    guard case let .choice(spec) = choice.interaction else { throw InboxError.invalidMedia }
    let option = try #require(spec.choices.last).id
    let digest = try ContentDigest("sha256:" + String(repeating: "cd", count: 32))
    let pin = try AnchoredPin(number: 1, candidateId: option, attachmentId: AttachmentId("shot"),
                              attachmentDigest: digest, point: NormalizedPoint(x: 0.5, y: 0.5),
                              frameMs: nil, note: nil)
    let note = CandidateNote(candidateId: option, attachmentDigest: digest, text: "Sharper")
    let answer = ChoiceAnswer(selectedChoiceId: option, customResponse: nil, scopes: [],
                              pins: [pin], candidateNotes: [note], flaggedPairIds: ["pair"])
    let session = try DraftSession(correcting: answered(choice, .choice(answer)))
    #expect(AnswerPayload.choose(option, scopes: [], carrying: session.document)
        == .choice(answer))
}

@Test func visualRecoveryListsTheSavedDecision() throws {
    let choice = try request(0)
    guard case let .choice(spec) = choice.interaction else { throw InboxError.invalidMedia }
    let option = try #require(spec.choices.last)
    let digest = try ContentDigest("sha256:" + String(repeating: "cd", count: 32))
    let pin = try AnchoredPin(number: 1, candidateId: option.id,
                              attachmentId: AttachmentId("shot"), attachmentDigest: digest,
                              point: NormalizedPoint(x: 0.5, y: 0.5), frameMs: nil, note: nil)
    var draft = blank(choice)
    draft.setVisualDraft(VisualDraft(selectedChoiceId: option.id, customResponse: "",
                                     scopes: [], pins: [pin], candidateNotes: [],
                                     flaggedPairIds: []))
    let lines = choice.recoveryLines(draft)
    #expect(lines.contains("Choice · \(option.label)"))
    #expect(lines.contains("Pins · 1"))
}

@Test func ordinarySendNeverBecomesACorrection() async throws {
    let response = try request(1)
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: response.authority.recipientId)
    let recorded = try answered(response, .respond("first"))
    let engine = try SyncEngine(account: account, transport: ReplayTransport(snapshot([recorded])))
    try await engine.synchronize()
    let actions = InboxActionController(engine: engine)
    await #expect(throws: InboxError.self) {
        try await actions.submit(.respond("second"), for: recorded, correcting: nil)
    }
    #expect(try await engine.current().0.journal.isEmpty)
    try await actions.submit(.respond("second"), for: recorded,
                             correcting: recorded.recordedAnswer?.eventId)
    let queued = try await engine.current().0.journal.map(\.operation)
    guard case .correct? = queued.first else {
        Issue.record("expected a correction")
        return
    }
}

@Test func restoringADraftReplacesTheLiveAnnotations() throws {
    let choice = try request(0)
    guard case let .choice(spec) = choice.interaction else { throw InboxError.invalidMedia }
    var live = try #require(VisualAnnotationStore(request: choice))
    let first = try #require(spec.choices.first).id
    live.select(first)
    for scope in spec.optionalScopes {
        live.setScope(scope, enabled: true)
    }
    var replacement = try #require(VisualAnnotationStore(request: choice))
    let last = try #require(spec.choices.last).id
    replacement.select(last)
    live.restore(replacement.draft)
    #expect(live.draft == replacement.draft)
}

@Test func adoptingABranchWithoutAVisualDraftClearsTheSelection() throws {
    let choice = try request(0)
    guard case let .choice(spec) = choice.interaction else { throw InboxError.invalidMedia }
    var live = try #require(VisualAnnotationStore(request: choice))
    try live.select(#require(spec.choices.first).id)
    let adopted = blank(choice)
    let fresh = try #require(VisualAnnotationStore(request: choice)).draft
    live.restore(adopted.visualDraft ?? fresh)
    #expect(live.draft.selectedChoiceId == nil)
    #expect(live.draft == fresh)
}

@Test func studyRecoveryKeepsThePrivateNoteBesideFeedback() throws {
    let rank = try request(5)
    var draft = blank(rank)
    draft.generalNote = "Private aside"
    draft.setStudyFeedback("Second set clipped")
    let lines = rank.recoveryLines(draft)
    #expect(lines.contains("Feedback · Second set clipped"))
    #expect(lines.contains("Note · Private aside"))
}

@Test func updateRequiresChangedSubmittedContent() throws {
    let choice = try request(0)
    guard case let .choice(spec) = choice.interaction else { throw InboxError.invalidMedia }
    let first = try #require(spec.choices.first)
    let last = try #require(spec.choices.last)
    let previous = AnswerPayload.choose(first.id, scopes: ["a", "b"], carrying: blank(choice))
    let recorded = try answered(choice, previous)
    let changed = AnswerPayload.choose(last.id, scopes: ["b", "a"], carrying: blank(choice))
    #expect(!recorded.changesAnswer(nil))
    #expect(!recorded.changesAnswer(previous))
    #expect(recorded.changesAnswer(changed))
    let reverted = AnswerPayload.choose(first.id, scopes: ["b", "a"], carrying: blank(choice))
    #expect(!recorded.changesAnswer(reverted))
    let reply = try answered(request(1), .respond("Original"))
    #expect(!reply.changesAnswer(.respond("Original")))
    #expect(reply.changesAnswer(.respond("Edited")))
    #expect(reply.changesAnswer(.respond("Original", wrapUp: true)))
    let empty = ResponseAnswer(text: "Original", wrapUp: false, attachments: [])
    #expect(try !answered(request(1), .response(empty)).changesAnswer(.respond("Original")))
    #expect(InboxActionController.issues(for: .respond("Edited"), request: reply,
                                         correcting: true).isEmpty)
}

@Test func visualCorrectionHintFollowsTheVisualSelection() throws {
    let shot = try image("shot")
    let visual = try request(spec([choice("a", [shot.id])], custom: true),
                             Evidence(declaredItemCount: 1, attachments: [shot]))
    let cleared = VisualDraft(selectedChoiceId: nil, customResponse: "", scopes: [], pins: [],
                              candidateNotes: [], flaggedPairIds: [])
    var draft = blank(visual)
    draft.selectedChoiceId = "a"
    draft.setVisualDraft(cleared)
    #expect(draft.sendHint(for: visual, correcting: true) == "Select an option or write a note")
    let plain = try request(0)
    var ordinary = blank(plain)
    ordinary.selectedChoiceId = "fast"
    ordinary.setVisualDraft(cleared)
    #expect(ordinary.sendHint(for: plain, correcting: true) == "Change your answer to update")
}

@Test func replyNoteLivesInDraftItemsApartFromLegacyText() throws {
    let choice = try request(0)
    var draft = blank(choice)
    draft.selectedChoiceId = "fast"
    draft.edit("response", digest: choice.revision.contentDigest) { $0.note = "abandoned" }
    draft.generalNote = "private"
    #expect(draft.replyText == nil)
    #expect(AnswerPayload.choose("fast", scopes: [], carrying: draft)
        == .choice(ChoiceAnswer(selectedChoiceId: "fast", customResponse: nil, scopes: [])))
    draft.replyText = "my note"
    let data = try JSONEncoder().encode(draft)
    let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(json["replyText"] == nil)
    var decoded = try JSONDecoder().decode(DraftDocument.self, from: data)
    #expect(decoded == draft && decoded.replyText == "my note")
    decoded.replyText = ""
    #expect(decoded.replyText == nil && decoded.items.count == draft.items.count - 1)
    let response = try request(1)
    let seeds: [(AnswerPayload, String)] = [
        (.choice(ChoiceAnswer(selectedChoiceId: "fast", customResponse: nil, note: "picked",
                              scopes: [])), "picked"),
        (.choice(ChoiceAnswer(selectedChoiceId: nil, customResponse: "custom", scopes: [])),
         "custom"),
        (.respond("typed"), "typed"),
    ]
    for (answer, text) in seeds {
        let open = text == "typed" ? response : choice
        var seeded = blank(open)
        seeded.seed(answer, for: open)
        #expect(seeded.replyText == text && seeded.reply(for: open, wrapUp: false) == answer)
        #expect(try seeded.reply(for: answered(open, answer), wrapUp: false) == nil)
    }
    var typed = blank(response)
    typed.seed(.respond("typed"), for: response)
    #expect(try typed.reply(for: answered(response, .respond("newer")), wrapUp: false)
        == .respond("typed"))
}

@Test func fixtureCorrectionNamesTheReplacedAnswer() async throws {
    let path = contractRoot.appending(path: "fixtures/synthetic/decision-cards/inbox.json").path
    let inbox = try FixtureInbox(path: path)
    let request = try #require(await inbox.snapshot().requests.compactMap { row in
        if case let .supported(value) = row {
            value
        } else {
            nil
        }
    }.first { InteractionKind($0.interaction) == .response })
    let submission = try AnswerSubmission.checked(.respond("first"), for: request)
    let first = try await inbox.submit(PendingSubmission(operation: .answer(submission)))
    #expect(first.event.supersedesEventId == nil)
    let correction = AnswerCorrection(supersedesEventId: first.event.eventId,
                                      submission: submission)
    let second = try await inbox.submit(PendingSubmission(operation: .correct(correction)))
    #expect(second.event.supersedesEventId == first.event.eventId)
}
