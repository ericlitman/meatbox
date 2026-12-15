import CryptoKit
import Foundation
import MeatboxCore
import TearPBT
import Testing

private func decode<T: Decodable>(_ type: T.Type, _ raw: JSONValue) throws -> T {
    try JSONDecoder().decode(type, from: JSONEncoder().encode(raw))
}

private func fields(_ raw: JSONValue?) throws -> [String: JSONValue] {
    guard case let .object(object) = raw else { throw ContractError.invalid("object") }
    return object
}

@Test func roundTripAndDigest() throws {
    let inbox = try fixture("mixed-inbox.json", as: [JSONValue].self)
    let samples = Gen.tuple(.int(in: 0 ... (inbox.count - 1)), .string(charset: .unicode))
    try checkProperty(samples) { context, sample in
        var request = try fields(inbox[sample.0]["request"])
        var presentation = try fields(request["presentation"])
        presentation["title"] = .string(sample.1)
        presentation["threadUrl"] = .string("t3-thread://v2/env/thread-\(sample.0)")
        request["presentation"] = .object(presentation)
        let original = JSONValue.object(request)
        let model = try decode(DecisionRequest.self, original)
        let encoded = try JSONValue(encoding: model)
        try context.assert(encoded == original)
        let reversed = JSONValue.object(Dictionary(uniqueKeysWithValues: request.reversed()))
        let first = try original.canonicalJSON()
        let second = try reversed.canonicalJSON()
        try context.assert(first.utf8.elementsEqual(second.utf8))
        let other = try decode(DecisionRequest.self, reversed)
        let before = try model.canonicalContent().map { SHA256.hash(data: $0) }
        let after = try other.canonicalContent().map { SHA256.hash(data: $0) }
        try context.assert(before != nil && before == after)
    }
}

@Test func unsupportedWrites() throws {
    let rows = try fixture("permission-verified-batch.json", as: [JSONValue].self)
    let original = try fields(rows[0]["request"])
    let samples = Gen.tuple(.int(in: 0 ... 9999), .string(charset: .unicode))
    try checkProperty(samples) { context, sample in
        var request = original
        let code: String
        switch sample.0 % 3 {
        case 0:
            request["schemaVersion"] = .number(Decimal(sample.0 + 2))
            code = "unsupported_schema_version"
        case 1:
            request["requiredFeatures"] = .array([.string(sample.1)])
            code = "unsupported_feature"
        default:
            request["interaction"] = .object(["kind": .string("new-" + sample.1),
                                              "summary": .null, "extra": .string(sample.1)])
            code = "unsupported_action"
        }
        let raw = JSONValue.object(request)
        let model = try decode(VersionedDecisionRequest.self, raw)
        let encoded = try JSONValue(encoding: model)
        try context.assert(encoded == raw)
        let issues = ContractCompatibility.checkWriteSupport(model)
        try context.assert(issues.map(\.code) == [code])
        let malformed = JSONValue.object(["kind": .string("permission"),
                                          "action": .string(sample.1)])
        let invalid = try? decode(InteractionSpec.self, malformed)
        try context.assert(invalid == nil)
        request["schemaVersion"] = .number(0)
        let zero = try? decode(VersionedDecisionRequest.self, .object(request))
        try context.assert(zero == nil)
    }
}

@Test func grantIsolationAndTerminalState() throws {
    let rows = try fixture("permission-verified-batch.json", as: [JSONValue].self)
    let original = try fields(rows[0]["request"])
    let answers = try fixture("permission-verified-batch.json", as: [FixtureRow].self)[0]
        .submissions
    let states = ["answered", "cancelled", "expired", "superseded", "handledElsewhere"]
    let now = try Timestamp("2026-06-10T12:00:00Z")
    try checkProperty(Gen.int(in: 0 ... 9999)) { context, seed in
        var request = original
        var revision = try fields(request["revision"])
        revision["state"] = .string(states[seed % states.count])
        request["revision"] = .object(revision)
        var authority = try fields(request["authority"])
        authority["kind"] = .string(seed.isMultiple(of: 2) ? "informational" : "advisoryDecision")
        request["authority"] = .object(authority)
        let model = try decode(DecisionRequest.self, .object(request))
        let issues = ContractCompatibility.validateAnswerPreFlight(
            request: model, submission: answers[seed % answers.count], now: now
        )
        let codes = issues.map(\.code)
        try context.assert(codes.contains("invalid_authority"))
        try context.assert(codes.contains("already_terminal"))
    }
}

@Test func blindEvidence() throws {
    let name = "rate-independent-clips.json"
    let original = try fields(fixture(name, as: [JSONValue].self)[0]["request"])
    let submission = try fixture(name, as: [FixtureRow].self)[0].submissions[0]
    let now = try Timestamp("2026-06-10T12:00:00Z")
    try checkProperty(Gen.int(in: 0 ... 3)) { context, index in
        var request = original
        var evidence = try fields(request["evidence"])
        guard case var .array(items) = evidence["attachments"] else {
            throw ContractError.invalid("attachments")
        }
        var item = try fields(items[index])
        item["blindSafe"] = .bool(false)
        items[index] = .object(item)
        evidence["attachments"] = .array(items)
        request["evidence"] = .object(evidence)
        let model = try decode(DecisionRequest.self, .object(request))
        let issues = ContractCompatibility.validateAnswerPreFlight(
            request: model, submission: submission, now: now
        )
        try context.assert(issues.map(\.code) == ["unsafe_blind_evidence"])
    }
}

@Test func blindDraftAndOwnership() throws {
    let rows = try fixture("lifecycle-events-and-drafts.json", as: [FixtureRow].self)
    let draft = try #require(rows.last?.draft?.items.first)
    let siblings = try fixture("sibling-threads.json", as: [FixtureRow].self)
    let event = try #require(siblings.first?.event)
    let receipt = try fields(JSONValue(encoding: siblings[0].acks?[0]))
    guard case let .supported(request) = rows[3].request,
          case let .rate(spec) = request.interaction
    else {
        throw ContractError.invalid("missing rating study")
    }
    try checkProperty(Gen.int(in: 0 ... 9999)) { context, seed in
        let item = spec.items[seed % spec.items.count]
        let media = request.evidence.attachments.first { $0.id == item.attachmentId }
        try context.assert(spec.blind && media?.blindSafe == true)
        let stale = draft.isStale(against: item.attachmentDigest)
        try context.assert(stale == (draft.itemId != item.id))
        var wrong = receipt
        wrong[seed.isMultiple(of: 2) ? "ownerConsumerId" : "conversationId"] = .string("x\(seed)")
        let ack = try decode(EventAcknowledgement.self, .object(wrong))
        let issue = event.validateAcknowledgement(ack)
        try context.assert(issue?.code == "consumer_ownership_mismatch")
    }
}

@Test func exactScalars() throws {
    let decimals = ["-0", "-0.00", "+5", ".5", "5.", "007", "1e3", " 8"]
    let dates = ["2023-02-29T23:59:59Z", "2024-02-29T23:59:60Z", "2024-02-29T23:59:59.Z",
                 "2024-02-29T23:59:59.1234567890Z", "2024-02-29T23:59:59+00:00"]
    try checkProperty(Gen.int(in: 0 ... 999_999_999)) { context, seed in
        let amount = try DecimalAmount("\(seed).00")
        let other = try DecimalAmount(String(seed))
        try context.assert(amount == other && amount.stringValue == "\(seed).00")
        let fraction = String(format: "%09d", seed)
        let instant = try Timestamp("2024-02-29T23:59:59.\(fraction)Z")
        let decoded = try Timestamp(instant.stringValue)
        try context.assert(instant == decoded && instant.nanoseconds == seed)
        let decimal = try? DecimalAmount(decimals[seed % decimals.count])
        let date = try? Timestamp(dates[seed % dates.count])
        try context.assert(decimal == nil && date == nil)
    }
}

private func contentHex(_ row: JSONValue) throws -> String {
    let model = try decode(DecisionRequest.self, #require(row["request"]))
    let bytes = try #require(try model.canonicalContent())
    return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

private func setting(_ value: JSONValue, _ path: [String], _ new: JSONValue) throws -> JSONValue {
    guard let key = path.first else { return new }
    let rest = Array(path.dropFirst())
    switch value {
    case var .object(fields):
        fields[key] = try setting(fields[key] ?? .null, rest, new)
        return .object(fields)
    case var .array(items):
        let index = try #require(Int(key))
        items[index] = try setting(items[index], rest, new)
        return .array(items)
    default:
        throw ContractError.invalid(key)
    }
}

private func preflight(_ row: JSONValue) throws -> [String] {
    guard case let .array(submissions)? = row["submissions"] else {
        throw ContractError.invalid("submissions")
    }
    let request = try decode(DecisionRequest.self, #require(row["request"]))
    let submission = try decode(AnswerSubmission.self, submissions[0])
    #expect(try JSONValue(encoding: submission) == submissions[0])
    let issues = try ContractCompatibility.validateAnswerPreFlight(
        request: request, submission: submission, now: Timestamp("2026-06-10T12:00:00Z")
    )
    return issues.map(\.code)
}

@Test func approvalRequiresPassingChecks() throws {
    let row = try fixture("build-check.json", as: [JSONValue].self)[0]
    for status in ["untouched", "later"] {
        let path = ["submissions", "0", "answer", "checks", "0", "result"]
        #expect(try preflight(setting(row, path, .string(status))) == ["failed_check"])
    }
}

@Test func ratingAllRequiresEveryItem() throws {
    var row = try fixture("rate-independent-clips.json", as: [JSONValue].self)[0]
    row = try setting(row, ["request", "interaction", "completion"], .string("all"))
    #expect(try preflight(row) == ["invalid_answer"])
    row = try setting(row, ["submissions", "0", "answer", "result", "ratings"], .array([]))
    #expect(try preflight(row) == ["invalid_answer"])
}

@Test func declaredCountMatchesItems() throws {
    let row = try fixture("rank-blind-study.json", as: [JSONValue].self)[0]
    let edited = try setting(row, ["request", "evidence", "declaredItemCount"], .number(3))
    #expect(try preflight(edited) == ["incomplete_baseline"])
}

@Test func choiceScopesNeedText() throws {
    var row = try fixture("choice-direction-with-price.json", as: [JSONValue].self)[0]
    row = try setting(row, ["request", "interaction", "optionalScopes"], .array([.string(" ")]))
    row = try setting(row, ["submissions", "0", "answer", "scopes"], .array([.string(" ")]))
    #expect(try preflight(row) == ["invalid_answer"])
}

@Test func answeredUnknownActionReadsLosslessly() throws {
    var raw = try #require(fixture("compatibility-future.json", as: [JSONValue].self)[2]["request"])
    raw = try setting(raw, ["revision", "state"], .string("answered"))
    let submission = JSONValue.object([
        "requestId": .string("record"), "baseRevision": .number(1),
        "idempotencyKey": .string("sign"),
        "answer": .object(["kind": .string("signature"), "releases": .array([.string("r1")])]),
    ])
    raw = try setting(raw, ["outcome"], .object([
        "kind": .string("answered"), "eventId": .string("signed"),
        "answeredAt": .string("2026-06-10T10:00:00Z"), "submission": submission,
    ]))
    let model = try decode(VersionedDecisionRequest.self, raw)
    #expect(try JSONValue(encoding: model) == raw)
    #expect(ContractCompatibility.checkWriteSupport(model).map(\.code) == ["unsupported_action"])
}

@Test func largeNumbersStayReadable() throws {
    let text = #"{"kind":"future","limit":1e200,"count":18446744073709551617}"#
    let action = try JSONDecoder().decode(InteractionSpec.self, from: Data(text.utf8))
    let encoded = try JSONEncoder().encode(action)
    #expect(try JSONDecoder().decode(InteractionSpec.self, from: encoded) == action)
}

@Test func comparisonCoverageOnlyBlocksApproval() throws {
    var row = try fixture("choice-direction-with-price.json", as: [JSONValue].self)[0]
    let media = try fixture("rank-blind-study.json", as: [JSONValue].self)[0]
    let interaction = ["request", "interaction"]
    let evidence = ["request", "evidence"]
    let answer = ["submissions", "0", "answer"]
    let pairs = (1 ... 23).map { index in
        JSONValue.object(["id": .string(String(index)), "name": .string("Frame \(index)"),
                          "beforeAttachmentId": .string("A"), "afterAttachmentId": .string("B"),
                          "isException": .bool(false)])
    }
    row = try setting(row, evidence, #require(media["request"]?["evidence"]))
    row = try setting(row, evidence + ["declaredItemCount"], .number(23))
    row = try setting(row, interaction + ["choices", "0", "requiresFullCoverage"], .bool(true))
    row = try setting(row, interaction + ["choices", "0", "attachmentIds"],
                      .array([.string("A"), .string("B")]))
    row = try setting(row, interaction + ["comparisonManifest"], .object(["pairs": .array(pairs)]))
    #expect(try preflight(row).isEmpty)
    #expect(try contentHex(row) ==
        "cb37a113434770136c3a8ee93d875e614dc07173478d8f0f2b89a217727ddd67")
    let fewer = try setting(row, evidence + ["declaredItemCount"], .number(22))
    #expect(try contentHex(fewer) != contentHex(row))
    let uncovered = try setting(row, interaction + ["comparisonManifest"], .null)
    let uncounted = try setting(uncovered, evidence + ["declaredItemCount"], .null)
    #expect(try preflight(uncounted) == ["incomplete_baseline"])
    let missing = JSONValue.object(["kind": .string("missing"), "reason": .string("Gone")])
    for incomplete in try [
        setting(row, evidence + ["declaredItemCount"], .number(24)),
        setting(row, evidence + ["attachments", "1", "availability"], missing),
        setting(row, interaction + ["comparisonManifest", "pairs", "0", "afterAttachmentId"],
                .string("unknown")),
    ] {
        #expect(try preflight(incomplete) == ["incomplete_baseline"])
        let changes = try setting(incomplete, answer + ["selectedChoiceId"], .string("review"))
        let flags = answer + ["flaggedPairIds"]
        #expect(try preflight(setting(changes, flags, .array([.string("1")]))).isEmpty)
        let duplicate = try setting(changes, flags, .array([.string("1"), .string("1")]))
        #expect(try preflight(duplicate) == ["invalid_answer"])
    }
}

@Test func pinsAndNotesBindToCandidateBytes() throws {
    var row = try fixture("choice-direction-with-price.json", as: [JSONValue].self)[0]
    let media = try fixture("rank-blind-study.json", as: [JSONValue].self)[0]
    guard case let .array(items)? = media["request"]?["evidence"]?["attachments"] else {
        throw ContractError.invalid("attachments")
    }
    let answer = ["submissions", "0", "answer"]
    row = try setting(row, ["request", "evidence", "attachments"], .array(items))
    row = try setting(row, ["request", "interaction", "choices", "0", "attachmentIds"],
                      .array([.string("A")]))
    for key in ["pins", "candidateNotes", "flaggedPairIds"] {
        row = try setting(row, answer + [key], .array([]))
    }
    #expect(try preflight(row).isEmpty)
    let digest = try #require(items[0]["availability"]?["digest"])
    row = try setting(row, answer + ["pins"], .array([.object([
        "number": .number(1), "candidateId": .string("fast"), "attachmentId": .string("A"),
        "attachmentDigest": digest, "point": .object(["x": .number(0), "y": .number(1)]),
        "frameMs": .number(42),
    ])]))
    row = try setting(row, answer + ["candidateNotes"], .array([.object([
        "candidateId": .string("fast"), "attachmentDigest": digest, "text": .string("Keep"),
    ])]))
    #expect(try preflight(row).isEmpty)
    for path in [["pins", "0", "candidateId"], ["candidateNotes", "0", "text"]] {
        #expect(try preflight(setting(row, answer + path, .string(" "))) == ["invalid_answer"])
    }
    let note = answer + ["candidateNotes", "0", "attachmentDigest"]
    let other = try #require(items[1]["availability"]?["digest"])
    #expect(try preflight(setting(row, note, other)) == ["invalid_answer"])
    #expect(throws: DecodingError.self) { try preflight(setting(row, note, .null)) }
}

@Test func brokenRankRequiresPermissionAndReason() throws {
    var row = try fixture("rank-blind-study.json", as: [JSONValue].self)[0]
    let path = ["submissions", "0", "answer", "result", "rankings", "0", "preference"]
    row = try setting(row, path, .object(["kind": .string("broken"), "reason": .string("Silent")]))
    #expect(try preflight(row) == ["invalid_answer"])
    row = try setting(row, ["request", "interaction", "permittedExceptions"],
                      .array([.string("broken")]))
    #expect(try preflight(row).isEmpty)
    #expect(try preflight(setting(row, path + ["reason"], .string(" "))) == ["invalid_answer"])
}

@Test(arguments: ["rank-blind-study.json", "rate-independent-clips.json"])
func studyNotesAndTranscripts(_ file: String) throws {
    var row = try fixture(file, as: [JSONValue].self)[0]
    guard case var .array(items)? = row["request"]?["evidence"]?["attachments"] else {
        throw ContractError.invalid("attachments")
    }
    let notes = ["submissions", "0", "answer", "itemNotes"]
    #expect(try preflight(setting(row, notes, .array([]))).isEmpty)
    row = try setting(row, notes, .array([.object([
        "itemId": #require(items[0]["id"]), "text": .string("Start"), "playheadMs": .number(2),
        "attachmentDigest": #require(items[0]["availability"]?["digest"]),
    ])]))
    #expect(try preflight(row).isEmpty)
    let wrong = try #require(items[1]["availability"]?["digest"])
    let stale = try setting(row, notes + ["0", "attachmentDigest"], wrong)
    #expect(try preflight(stale) == ["invalid_answer"])
    let script = try setting(items[0], ["id"], .string("script"))
    try items.append(setting(script, ["blindSafe"], .bool(false)))
    items[0] = try setting(items[0], ["transcriptAttachmentId"], .string("script"))
    row = try setting(row, ["request", "evidence", "attachments"], .array(items))
    #expect(try preflight(row) == ["unsafe_blind_evidence"])
    let missing = JSONValue.object(["kind": .string("missing"), "reason": .string("Gone")])
    let gone = try setting(setting(items[1], ["id"], .string("gone")), ["availability"], missing)
    items[0] = try setting(items[0], ["transcriptAttachmentId"], .string("gone"))
    row = try setting(row, ["request", "evidence", "attachments"], .array(items + [gone]))
    #expect(try preflight(row) == ["missing_evidence"])
}

@Test func canonicalBriefAndTranscript() throws {
    var row = try fixture("rank-blind-study.json", as: [JSONValue].self)[0]
    let item = ["request", "evidence", "attachments", "2"]
    row = try setting(row, item + ["webBrief"], .object([
        "desktopPreferred": .bool(true), "minimumWidthPt": .number(768),
        "mobileSummary": .string("A/B"), "allowedFocusIds": .array([.string("intro")]),
    ]))
    row = try setting(row, item + ["transcriptAttachmentId"], .string("A"))
    row = try setting(row, item + ["peaks"], .array([.number(0), .number(255)]))
    #expect(try preflight(row).isEmpty)
    let model = try decode(DecisionRequest.self, #require(row["request"]))
    #expect(try JSONValue(encoding: model) == row["request"])
    #expect(try contentHex(row) ==
        "2a69943a6d79ca146a22d6c4871f6c54dc456acb586013eb283c373a9d4cd765")
}

@Test func buildLinkRequiresSchemeAndHost() throws {
    let row = try fixture("build-check.json", as: [JSONValue].self)[0]
    let path = ["request", "interaction", "appLinkUrl"]
    let valid = ["https://testflight.apple.com/join/a", "itms-beta://beta.apple.com/a",
                 "HTTPS://testflight.apple.com/join/a", "ITMS-BETA://beta.apple.com/a"]
    for link in valid {
        #expect(try preflight(setting(row, path, .string(link))).isEmpty)
    }
    for link in [
        "", "http://example.org", "https://", "itms-beta:///bad", "https://a b",
        "https://example.org/%zz", "https://a@b@example.org", "https://user:pass@example.org",
        "https://example.org:+443", "https://example.org:",
    ] {
        #expect(try preflight(setting(row, path, .string(link))) == ["invalid_app_link"])
    }
}
