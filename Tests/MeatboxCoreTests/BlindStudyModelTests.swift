import Foundation
@testable import MeatboxCore
import TearPBT
import Testing

private func study(_ variants: [StudyItem], other: [RankSet] = []) -> RankSpec {
    RankSpec(sourceRevision: 1, blind: true, completion: .allowEarlyStop,
             allowNoPreference: true, permittedExceptions: ["broken"],
             sets: [RankSet(id: "first", variants: variants)] + other)
}

private func variants(_ request: DecisionRequest, count: Int) throws -> [StudyItem] {
    try (0 ..< count).map { index in
        let source = request.evidence.attachments[index % request.evidence.attachments.count]
        guard case let .present(media) = source.availability else { throw InboxError.invalidMedia }
        return StudyItem(id: "variant-\(count - index)", displayLabel: "Creator",
                         attachmentId: source.id, attachmentDigest: media.digest)
    }
}

private func rankRequest() throws -> DecisionRequest {
    try #require(mixedRequests().first {
        if case .rank = $0.interaction {
            return true
        }
        return false
    })
}

private extension BlindStudyEngine {
    mutating func pickNext(_ id: String) {
        pick(id, as: nextPlace ?? 0)
    }

    mutating func undoShownPick() {
        undoLastPick(showing: picks, preference)
    }
}

private func blank(_ request: DecisionRequest) -> DraftDocument {
    DraftDocument(request: request, updatedAt: request.revision.updatedAt)
}

private func study(
    _ spec: RankSpec,
    _ request: DecisionRequest,
    _ document: DraftDocument? = nil
) throws -> BlindStudyEngine {
    try BlindStudyEngine(spec: spec, evidence: request.evidence,
                         document: document ?? blank(request))
}

@Test func favoriteLastThenRemaining() throws {
    let request = try rankRequest()
    try checkProperty(Gen.int(in: 2 ... 32), seed: 20) { context, count in
        let items = try variants(request, count: count)
        var engine = try study(study(items), request)
        let ids = items.map(\.id)
        try context.assert(engine.picks.isEmpty && engine.current.variants == items)
        for index in 0 ..< count - 1 {
            let place = index == 0 ? 1 : index == 1 ? count : index
            try context.assert(engine.nextPlace == place && engine.answer() == nil)
            engine.pickNext(ids[index])
        }
        let expected = [ids[0]] + Array(ids.dropFirst(2)) + [ids[1]]
        try context.assert(engine.preference == .ordered(Ordering(variantIds: expected)))
        try context.assert(engine.answer() != nil && engine.nextPlace == nil)
        engine.undoShownPick()
        try context.assert(engine.answer() == nil && engine.picks.count == count - 2)
    }
}

@Test func studyTransitions() throws {
    let request = try rankRequest()
    let items = try variants(request, count: 3)
    let spec = study(items)
    let actions = Gen.array(Gen.int(in: 0 ... 7), minLength: 12, maxLength: 48)
    try checkProperty(actions, seed: 201) { context, commands in
        var model = [Int]()
        var engine = try study(spec, request)
        for action in commands {
            let done = model.count == 2 || (model.last ?? 0) >= 3
            if !done, action <= 4, !model.contains(action) {
                model.append(action)
            }
            switch action {
            case 0 ... 2:
                engine.pickNext(items[action].id)

            case 3:
                engine.noPreference()

            case 4:
                engine.broken(reason: "Missing ending")

            case 5:
                engine.undoShownPick()
                _ = model.popLast()

            case 6:
                let saved = try JSONEncoder().encode(engine.document)
                engine = try study(spec, request,
                                   JSONDecoder().decode(DraftDocument.self, from: saved))

            default: engine.go(to: 0)
            }
            let complete = model.count == 2 || (model.last ?? 0) >= 3
            try context.assert((engine.answer() != nil) == complete)
            try context.assert(engine.picks == model.filter { $0 < 3 }.map { items[$0].id })
            try context.assert(engine.answer(earlyStop: " \n") == nil)
            guard case let .earlyStop(partial)? = engine.answer(earlyStop: "Stopped")?.result
            else { throw ContractError.invalid("early stop") }
            try context.assert(partial.observations.count == (complete ? 1 : 0))
        }
    }
}

@Test func replacementInvalidatesOnlyAffectedSet() throws {
    let request = try rankRequest()
    let samples = try variants(request, count: 4)
    let other = [RankSet(id: "second", variants: Array(samples.suffix(2)))]
    let spec = study(Array(samples.prefix(3)), other: other)
    var engine = try study(spec, request)
    engine.pickNext(samples[1].id)
    engine.pickNext(samples[0].id)
    engine.go(to: engine.nextUnrated())
    #expect(engine.index == 1)
    engine.noPreference()
    var updated = spec.sets[0].variants
    updated[0] = StudyItem(id: samples[0].id, displayLabel: "Replacement",
                           attachmentId: samples[3].attachmentId,
                           attachmentDigest: samples[3].attachmentDigest)
    let revised = study(updated, other: other)
    var resumed = try study(revised, request, engine.document)
    #expect(resumed.index == 0 && resumed.preference == nil)
    resumed.go(to: 1)
    #expect(resumed.preference == .noPreference)
    let missing = Evidence(declaredItemCount: nil,
                           attachments: Array(request.evidence.attachments.dropLast()))
    var incomplete = try BlindStudyEngine(spec: revised, evidence: missing,
                                          document: blank(request))
    incomplete.pickNext(samples[1].id)
    incomplete.pickNext(samples[2].id)
    #expect(incomplete.preference == nil)
    incomplete.broken(reason: "Unavailable")
    #expect(incomplete.preference == .broken(BrokenItem(reason: "Unavailable")))
    let label = BlindMetadataSanitizer.label(for: updated[0], blind: true, index: 1, set: 11)
    #expect(label == "Blind Study · Set 11 · Sample B")
}

private struct StudyPeer: DraftTransport {
    let store: DraftFileStore

    func putDraft(_ draft: DraftDocument, expectedVersion: UInt64) throws -> RemoteDraft {
        let remote = RemoteDraft(draftVersion: expectedVersion + 1, draft: draft.synced,
                                 conflictBranches: [])
        try store.receive(remote)
        return remote
    }
}

@MainActor @Test func thirteenSetsResumeOnPeer() async throws {
    let request = try rankRequest()
    let items = try variants(request, count: 3)
    let sets = (1 ... 12).map { RankSet(id: "set-\($0)", variants: items) }
    let spec = study(items, other: sets)
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = request.authority.recipientId
    let phone = DraftFileStore(account: AccountDirectory(root: root, accountId: account))
    let peer = AccountDirectory(root: root.appending(component: "mac"), accountId: account)
    let mac = DraftFileStore(account: peer)
    let coordinator = DraftSyncCoordinator(store: phone, transport: StudyPeer(store: mac))
    let session = try DraftSession(request: request, store: phone, sync: coordinator)
    let evidence = request.evidence
    for _ in 1 ... 4 {
        session.update { document in
            guard var engine = try? BlindStudyEngine(spec: spec, evidence: evidence,
                                                     document: document) else { return }
            engine.pickNext(items[2].id)
            engine.pickNext(items[0].id)
            document = engine.document
        }
        await session.flush()
    }
    let loaded = try #require(try mac.load(request.identity.requestId,
                                           revision: request.revision.revision))
    var resumed = try study(spec, request, loaded.draft)
    #expect(resumed.index == 4 && resumed.answer() == nil)
    for _ in 5 ... 13 {
        resumed.noPreference()
        resumed.go(to: resumed.nextUnrated())
    }
    guard case let .complete(result)? = resumed.answer()?.result else {
        Issue.record("Missing complete rankings")
        return
    }
    #expect(result.rankings.count == 13)
}

@Test func sharedVariantNotesAppearOnce() throws {
    let request = try rankRequest()
    let samples = try variants(request, count: 3)
    let spec = study(Array(samples.prefix(2)),
                     other: [RankSet(id: "second", variants: Array(samples.suffix(2)))])
    var document = blank(request)
    document.addNote("Hiss", at: PlayheadAnchor(item: samples[1], playheadMs: 5))
    let engine = try study(spec, request, document)
    #expect(engine.answer(earlyStop: "Stopped")?.itemNotes?.count == 1)
}

@Test func revokedExceptionsDoNotBlockRanking() throws {
    let request = try rankRequest()
    let items = try variants(request, count: 2)
    var engine = try study(study(items), request)
    engine.noPreference()
    let strict = RankSpec(sourceRevision: 1, blind: true, completion: .allowEarlyStop,
                          allowNoPreference: false, permittedExceptions: [],
                          sets: [RankSet(id: "first", variants: items)])
    var resumed = try study(strict, request, engine.document)
    resumed.pickNext(items[0].id)
    #expect(resumed.preference == .ordered(Ordering(variantIds: items.map(\.id))))
}

@Test func setWritesLeaveRealItemWithSetId() throws {
    let request = try rankRequest()
    var items = try variants(request, count: 2)
    items[0] = StudyItem(id: "first", displayLabel: "Creator", attachmentId: items[0].attachmentId,
                         attachmentDigest: items[0].attachmentDigest)
    let real = ItemDraft(itemId: "first", attachmentDigest: items[0].attachmentDigest,
                         note: "Keep", pins: [], viewport: nil, playheadMs: nil,
                         ratingDraft: nil)
    var document = blank(request)
    document.items = [real]
    var engine = try study(study(items), request, document)
    engine.pickNext(items[1].id)
    engine.undoShownPick()
    engine.noPreference()
    #expect(engine.preference == .noPreference)
    #expect(engine.document.items.first == real && engine.document.items.count == 2)
    #expect(engine.document.item("first", digest: items[0].attachmentDigest) == real)
}

@MainActor @Test func reviewSaveKeepsNewerPeerProgress() throws {
    let request = try rankRequest()
    let items = try variants(request, count: 2)
    let spec = study(items, other: [RankSet(id: "second", variants: items)])
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let store = DraftFileStore(account: account)
    let sync = DraftSyncCoordinator(store: store, transport: StudyPeer(store: store))
    let mine = try DraftSession(request: request, store: store, sync: sync)
    let peer = try DraftSession(request: request, store: store, sync: sync)
    let evidence = request.evidence
    peer.update { document in
        guard var engine = try? BlindStudyEngine(spec: spec, evidence: evidence,
                                                 document: document) else { return }
        engine.go(to: 1)
        engine.noPreference()
        document = engine.document
    }
    mine.update { document in
        guard var engine = try? BlindStudyEngine(spec: spec, evidence: evidence,
                                                 document: document) else { return }
        engine.go(to: 0)
        engine.pickNext(items[0].id)
        document = engine.document
    }
    let loaded = try #require(try store.load(request.identity.requestId,
                                             revision: request.revision.revision))
    #expect(mine.document == loaded.draft)
    var resumed = try study(spec, request, loaded.draft)
    resumed.go(to: 0)
    #expect(resumed.preference == .ordered(Ordering(variantIds: [items[0].id, items[1].id])))
    resumed.go(to: 1)
    #expect(resumed.preference == .noPreference)
}

@MainActor @Test func staleFavoriteTapIsNotReplayedAsLast() throws {
    let request = try rankRequest()
    let items = try variants(request, count: 3)
    let spec = study(items)
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let store = DraftFileStore(account: account)
    let sync = DraftSyncCoordinator(store: store, transport: StudyPeer(store: store))
    let mine = try DraftSession(request: request, store: store, sync: sync)
    let peer = try DraftSession(request: request, store: store, sync: sync)
    let evidence = request.evidence
    let favorite = { (session: DraftSession, id: String) in
        session.update { document in
            guard var engine = try? BlindStudyEngine(spec: spec, evidence: evidence,
                                                     document: document) else { return }
            engine.pick(id, as: 1)
            document = engine.document
        }
    }
    favorite(peer, items[0].id)
    favorite(mine, items[1].id)
    let loaded = try #require(try store.load(request.identity.requestId,
                                             revision: request.revision.revision))
    let resumed = try study(spec, request, loaded.draft)
    #expect(resumed.picks == [items[0].id] && resumed.preference == nil)
}

private func editing(
    _ request: DecisionRequest,
    dropping attachment: String? = nil
) throws -> DecisionRequest {
    let data = try JSONEncoder().encode(request)
    var root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    var interaction = try #require(root["interaction"] as? [String: Any])
    interaction["permittedExceptions"] = ["broken"]
    root["interaction"] = interaction
    var evidence = try #require(root["evidence"] as? [String: Any])
    let attachments = try #require(evidence["attachments"] as? [[String: Any]])
    evidence["attachments"] = attachments.filter { $0["id"] as? String != attachment }
    root["evidence"] = evidence
    return try JSONDecoder().decode(DecisionRequest.self,
                                    from: JSONSerialization.data(withJSONObject: root))
}

@Test func brokenSetWithMissingEvidenceCannotSubmit() throws {
    let complete = try editing(rankRequest())
    let missing = try editing(rankRequest(), dropping: "D")
    guard case let .rank(spec) = missing.interaction else { throw InboxError.invalidMedia }
    var engine = try BlindStudyEngine(spec: spec, evidence: missing.evidence,
                                      document: blank(missing))
    for _ in spec.sets {
        engine.broken(reason: "Unavailable")
        engine.go(to: engine.nextUnrated())
    }
    let answer = try #require(engine.answer())
    #expect(throws: InboxError.self) {
        try AnswerSubmission.checked(.rank(answer), for: missing)
    }
    #expect(try AnswerSubmission.checked(.rank(answer), for: complete).answer == .rank(answer))
}

@Test func undoOfShownFavoriteKeepsUnseenPeerPick() throws {
    let request = try rankRequest()
    let items = try variants(request, count: 3)
    var shown = try study(study(items), request)
    shown.pickNext(items[0].id)
    var latest = shown
    latest.pickNext(items[1].id)
    latest.undoLastPick(showing: shown.picks, shown.preference)
    #expect(latest.picks == [items[0].id, items[1].id])
    latest.undoShownPick()
    #expect(latest.picks == [items[0].id])
}

@Test func privateNoteNeverBecomesEarlyStopFeedback() throws {
    let request = try rankRequest()
    var document = blank(request)
    document.generalNote = "private"
    var engine = try study(study(variants(request, count: 2)), request, document)
    #expect(engine.feedback.isEmpty)
    engine.setFeedback("shared")
    #expect(engine.feedback == "shared" && engine.document.generalNote == "private")
    let result = engine.answer(earlyStop: engine.feedback)?.result
    #expect(result == .earlyStop(PartialRankings(feedback: "shared", observations: [])))
}
