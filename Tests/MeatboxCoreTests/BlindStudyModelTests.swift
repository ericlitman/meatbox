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

@Test func favoriteLastThenRemaining() throws {
    let request = try rankRequest()
    try checkProperty(Gen.int(in: 2 ... 32), seed: 20) { context, count in
        let items = try variants(request, count: count)
        let spec = study(items)
        var engine = try BlindStudyEngine(spec: spec, evidence: request.evidence)
        let ids = items.map(\.id)
        engine.view(ids.last ?? "")
        try context.assert(engine.picks.selected.isEmpty && engine.current.variants == items)
        for index in 0 ..< count - 1 {
            let place = index == 0 ? 1 : index == 1 ? count : index
            try context.assert(engine.nextPlace == place && engine.answer() == nil)
            engine.pick(ids[index])
        }
        let expected = [ids[0]] + Array(ids.dropFirst(2)) + [ids[1]]
        try context.assert(engine.preference == .ordered(Ordering(variantIds: expected)))
        try context.assert(engine.answer() != nil && engine.nextPlace == nil)
        engine.undoLastPick()
        try context.assert(engine.answer() == nil && engine.picks.selected.count == count - 2)
    }
}

@Test func studyTransitions() throws {
    let request = try rankRequest()
    let items = try variants(request, count: 3)
    let spec = study(items)
    let actions = Gen.array(Gen.int(in: 0 ... 7), minLength: 12, maxLength: 48)
    try checkProperty(actions, seed: 201) { context, commands in
        var model = [Int]()
        var engine = try BlindStudyEngine(spec: spec, evidence: request.evidence)
        var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
        for action in commands {
            let done = model.count == 2 || (model.last ?? 0) >= 3
            if !done, action <= 4, !model.contains(action) {
                model.append(action)
            }
            switch action {
            case 0 ... 2:
                engine.pick(items[action].id)

            case 3:
                engine.noPreference()

            case 4:
                engine.broken(reason: "Missing ending")

            case 5:
                engine.undoLastPick()
                _ = model.popLast()

            case 6:
                try draft.setReview(engine.progress)
                engine = try BlindStudyEngine(spec: spec, evidence: request.evidence, draft: draft)

            default: engine.view(items[1].id)
            }
            let complete = model.count == 2 || (model.last ?? 0) >= 3
            try context.assert((engine.answer() != nil) == complete)
            try context
                .assert(engine.picks.selected == model.filter { $0 < 3 }.map { items[$0].id })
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
    var engine = try BlindStudyEngine(spec: spec, evidence: request.evidence)
    engine.pick(samples[1].id)
    engine.pick(samples[0].id)
    engine.nextUnrated()
    #expect(engine.index == 1)
    engine.noPreference()
    var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    try draft.setReview(engine.progress)
    var updated = spec.sets[0].variants
    updated[0] = StudyItem(id: samples[0].id, displayLabel: "Replacement",
                           attachmentId: samples[3].attachmentId,
                           attachmentDigest: samples[3].attachmentDigest)
    let revised = study(updated, other: other)
    var resumed = try BlindStudyEngine(spec: revised, evidence: request.evidence, draft: draft)
    #expect(resumed.preference == .noPreference)
    resumed.nextUnrated()
    #expect(resumed.index == 0 && resumed.preference == nil)
    #expect(resumed.progress.history.first?.selected == [samples[1].id, samples[0].id])
    let missing = Evidence(declaredItemCount: nil,
                           attachments: Array(request.evidence.attachments.dropLast()))
    var incomplete = try BlindStudyEngine(spec: revised, evidence: missing)
    incomplete.pick(samples[1].id)
    incomplete.pick(samples[2].id)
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

@Test func thirteenSetsResumeOnPeer() async throws {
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
    let document = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    let draft = ReviewDraft(document: document, store: phone, sync: coordinator)
    var engine = try BlindStudyEngine(spec: spec, evidence: request.evidence)
    var saved = engine.progress
    for _ in 1 ... 4 {
        engine.pick(items[2].id)
        engine.pick(items[0].id)
        engine.nextUnrated()
        saved = try draft.save(engine.progress, from: saved)
        try await draft.synchronize()
    }
    let loaded = try mac.load(document.requestId, revision: document.baseRevision)
    var resumed = try BlindStudyEngine(spec: spec, evidence: request.evidence, draft: loaded?.draft)
    #expect(resumed.index == 4 && resumed.answer() == nil)
    for _ in 5 ... 13 {
        resumed.noPreference()
        resumed.nextUnrated()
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
    var engine = try BlindStudyEngine(spec: spec, evidence: request.evidence)
    let anchor = engine.progress.media.capturePlayheadAnchor(for: samples[1], playheadMs: 5)
    engine.progress.media.addNote("Hiss", at: anchor)
    #expect(engine.answer(earlyStop: "Stopped")?.itemNotes?.count == 1)
}

@Test func revokedExceptionsDoNotBlockRanking() throws {
    let request = try rankRequest()
    let items = try variants(request, count: 2)
    var engine = try BlindStudyEngine(spec: study(items), evidence: request.evidence)
    engine.noPreference()
    var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    try draft.setReview(engine.progress)
    let strict = RankSpec(sourceRevision: 1, blind: true, completion: .allowEarlyStop,
                          allowNoPreference: false, permittedExceptions: [],
                          sets: [RankSet(id: "first", variants: items)])
    var resumed = try BlindStudyEngine(spec: strict, evidence: request.evidence, draft: draft)
    resumed.pick(items[0].id)
    #expect(resumed.preference == .ordered(Ordering(variantIds: items.map(\.id))))
}

@Test func reviewMarkerNeverClaimsRealItemDraft() throws {
    let request = try rankRequest()
    var items = try variants(request, count: 2)
    items[0] = StudyItem(id: "meatbox.review", displayLabel: "Creator",
                         attachmentId: items[0].attachmentId,
                         attachmentDigest: items[0].attachmentDigest)
    let spec = study(items)
    var engine = try BlindStudyEngine(spec: spec, evidence: request.evidence)
    engine.pick(items[1].id)
    var draft = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    var impostor = draft
    try impostor.setReview(BlindStudyEngine.Progress())
    let envelope = try #require(impostor.items.first?.ratingDraft)
    let real = ItemDraft(itemId: "meatbox.review", attachmentDigest: items[0].attachmentDigest,
                         note: "Keep", pins: [], viewport: nil, playheadMs: nil,
                         ratingDraft: envelope)
    draft.items = [real]
    #expect(try draft.review(BlindStudyEngine.Progress.self) == nil)
    try draft.setReview(engine.progress)
    #expect(draft.items.first == real && draft.items.count == 2)
    #expect(draft.item("meatbox.review", digest: items[0].attachmentDigest) == real)
    let resumed = try BlindStudyEngine(spec: spec, evidence: request.evidence, draft: draft)
    #expect(resumed.progress == engine.progress)
    try draft.setReview(BlindStudyEngine.Progress())
    #expect(draft.items.first == real && draft.items.count == 2)
}

@Test func reviewSaveKeepsNewerPeerProgress() throws {
    let request = try rankRequest()
    let items = try variants(request, count: 2)
    let spec = study(items, other: [RankSet(id: "second", variants: items)])
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: request.authority.recipientId)
    let store = DraftFileStore(account: account)
    let sync = DraftSyncCoordinator(store: store, transport: StudyPeer(store: store))
    let document = DraftDocument(request: request, updatedAt: request.revision.updatedAt)
    let draft = ReviewDraft(document: document, store: store, sync: sync)
    var mine = try BlindStudyEngine(spec: spec, evidence: request.evidence)
    let start = mine.progress
    var peer = mine
    peer.go(to: 1)
    peer.noPreference()
    _ = try draft.save(peer.progress, from: start)
    mine.pick(items[0].id)
    let merged = try draft.save(mine.progress, from: start)
    let loaded = try store.load(document.requestId, revision: document.baseRevision)?.draft
    let resumed = try BlindStudyEngine(spec: spec, evidence: request.evidence, draft: loaded)
    #expect(merged == resumed.progress)
    #expect(resumed.progress.sets["first"]?.selected == [items[0].id])
    #expect(resumed.progress.sets["second"]?.exception == .noPreference)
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
    var engine = try BlindStudyEngine(spec: spec, evidence: missing.evidence)
    for _ in spec.sets {
        engine.broken(reason: "Unavailable")
        engine.nextUnrated()
    }
    let answer = try #require(engine.answer())
    #expect(throws: InboxError.self) {
        try AnswerSubmission.checked(.rank(answer), for: missing)
    }
    #expect(try AnswerSubmission.checked(.rank(answer), for: complete).answer == .rank(answer))
}
