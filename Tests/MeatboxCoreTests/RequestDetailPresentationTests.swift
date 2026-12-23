import Foundation
@testable import MeatboxCore
import Testing

private func detail(
    _ source: DecisionRequest, _ answer: AnswerPayload
) throws -> RequestDetailPresentation {
    try RequestDetailPresentation(answered(source, answer), cache: InboxCache(),
                                  now: source.revision.receivedAt.date)
}

@Test func readerLabels() throws {
    let labels = [("approve", "Approve"), ("reject", "Reject"), ("API", "API"),
                  ("reTry", "reTry"), ("no thanks", "no thanks")]
    for (label, display) in labels {
        let item = choice(label, [])
        #expect(item.displayLabel == display)
        #expect(item.displayEffect == nil)
        #expect(item.label == label)
    }
    let names = [("ui-brief-a12b34.html", "Design preview"),
                 ("brief-f00.html", "Brief"), ("draft.html", "draft.html")]
    for (name, display) in names {
        let item = try image(name, type: "text/html; charset=")
        #expect(item.isHTML && item.displayLabel == display)
        #expect(item.detailFilename == (name == display ? nil : name))
    }
}

@Test func briefMetadataKeepsComparisonImages() throws {
    let before = try image("before")
    guard case var .object(raw) = try JSONValue(encoding: image("after")) else {
        throw ContractError.invalid("after")
    }
    raw["webBrief"] = .object(["desktopPreferred": .bool(false), "allowedFocusIds": .array([])])
    let after = try JSONDecoder().decode(MeatboxCore.Attachment.self,
                                         from: JSONEncoder().encode(JSONValue.object(raw)))
    let pair = ComparisonPair(id: "page", name: "Page", beforeAttachmentId: before.id,
                              afterAttachmentId: after.id, isException: false,
                              exceptionSummary: nil)
    let options = spec([choice("approve", [], approval: true)], pairs: [pair])
    let store = try annotations(
        options,
        Evidence(declaredItemCount: 1, attachments: [before, after])
    )
    #expect(store.manifest?.coverageStatus == .complete)
}

@Test func backgroundMarkdownFormatsOnlyDelimitedSpans() throws {
    let literal = [
        "Use 2 * 3, not 4 * 5", "4096 * 4096 px", "2*3*4", "data:image/* and image/*",
        "*.swift and *.rs", "src/**/*.swift and **/*.md", "a/**/foo/**/b", "src/*test*/x",
        "x**y**z", "*args, **kwargs", "HEAD~1 and HEAD~2", "a_b_c.swift and __tests__/x",
        "call __init__ then __post_init__", "foo_bar_baz and _private_ name", #"C:\Users\a\_b"#,
        "&amp; <b>x</b>",
    ]
    let formatted: [(String, [BackgroundRun])] = try [
        (
            "&amp; [docs](https://x.com) <b>x</b>",
            [
                .text("&amp; "),
                .link(label: "docs", destination: #require(URL(string: "https://x.com"))),
                .text(" <b>x</b>"),
            ]
        ),
        ("**bold**", [.strong("bold")]),
        ("*it*", [.emphasis("it")]),
        ("(*note*)", [.text("("), .emphasis("note"), .text(")")]),
        ("**a * b**", [.strong("a * b")]),
        ("**path/to/x**", [.strong("path/to/x")]),
        ("`a_b*c`", [.code("a_b*c")]),
    ]
    for (source, runs) in literal.map({ ($0, [BackgroundRun.text($0)]) }) + formatted {
        #expect(try BackgroundBlock.blocks(in: source) == [.paragraph(runs)], "\(source)")
    }
}

private func url(_ value: String) throws -> URL {
    try #require(URL(string: value))
}

@Test func backgroundMarkdownLinksAcceptAnyScheme() throws {
    let links = [
        ("https", "https://example.com/a(b)"), ("http", "http://example.com"),
        ("t3-thread", "t3-thread://thread/123"), ("t3code", "t3code://open/123"),
        ("meatbox", "meatbox://request/123"), ("linear", "linear://issue/MEAT-164"),
        ("obsidian", "obsidian://open?vault=Notes"), ("mailto", "mailto:user@example.com"),
        ("custom", "custom://value"),
    ]
    for (_, destination) in links {
        let expected = try BackgroundRun.link(label: "label", destination: url(destination))
        #expect(try BackgroundBlock
            .blocks(in: "[label](\(destination))") == [.paragraph([expected])])
    }
}

@Test func backgroundMarkdownLinkFormattingAndBoundaries() throws {
    let cases: [(String, [BackgroundRun])] = try [
        ("**[bold](https://example.com)**", [
            .strongRuns([.link(label: "bold", destination: url("https://example.com"))]),
        ]),
        ("*[italic](linear://issue/1)*", [
            .emphasisRuns([.link(label: "italic", destination: url("linear://issue/1"))]),
        ]),
        ("[label](https://example.com/a(b))", [
            .link(label: "label", destination: url("https://example.com/a(b)")),
        ]),
        ("before [label](https://example.com) **bold** `code`", [
            .text("before "), .link(label: "label", destination: url("https://example.com")),
            .text(" "), .strong("bold"), .text(" "), .code("code"),
        ]),
        ("[run](/workflows?run=1) is **bold**", [
            .text("[run](/workflows?run=1) is "), .strong("bold"),
        ]),
        ("[empty](foo:)", [.text("[empty](foo:)")]),
        ("[empty](foo://)", [.text("[empty](foo://)")]),
        ("[empty](mailto:)", [.text("[empty](mailto:)")]),
        ("`[code](https://example.com)`", [.code("[code](https://example.com)")]),
        ("https://www.Example.com/path, obsidian://open!", [
            .link(label: "example.com", destination: url("https://www.Example.com/path")),
            .text(", "), .link(label: "obsidian", destination: url("obsidian://open")),
            .text("!"),
        ]),
        ("\"https://example.com/quoted\" and <https://x.com/a>", [
            .text("\""), .link(
                label: "example.com",
                destination: url("https://example.com/quoted")
            ),
            .text("\" and <"), .link(label: "x.com", destination: url("https://x.com/a")),
            .text(">"),
        ]),
        ("[label](/relative) and [unfinished](https://example.com", [
            .text("[label](/relative) and [unfinished](https://example.com"),
        ]),
    ]
    for (source, expected) in cases {
        #expect(try BackgroundBlock.blocks(in: source) == [.paragraph(expected)], "\(source)")
    }
}

@Test func backgroundMarkdownLinksInHeadingsAndLists() throws {
    #expect(try BackgroundBlock.blocks(in: "# [heading](t3-thread://thread/1)") == [
        .heading(
            level: 1,
            runs: [.link(label: "heading", destination: url("t3-thread://thread/1"))]
        ),
    ])
    #expect(try BackgroundBlock.blocks(in: "- [item](linear://issue/1)") == [
        .listItem(
            marker: "•",
            depth: 0,
            runs: [.link(label: "item", destination: url("linear://issue/1"))]
        ),
    ])
}

@Test func backgroundMarkdownBlocks() throws {
    let spans: [BackgroundRun] = [
        .code("foo"), .text(" "), .strong("bar"), .text(" "), .emphasis("baz"),
    ]
    let formatted = "`foo` **bar** *baz*"
    let cases: [(String, [BackgroundBlock])] = [
        ("", []), ("\n  \t\n", []),
        ("#nospace\n####### seven", [.paragraph([.text("#nospace\n####### seven")])]),
        ("\nFirst\nwrapped\n\n\nSecond\n \t\nThird\n", [
            .paragraph([.text("First\nwrapped")]), .paragraph([.text("Second")]),
            .paragraph([.text("Third")]),
        ]),
        ("Intro\r\n## Heading\r\nNext\r\nline\r\n\r\nLast", [
            .paragraph([.text("Intro")]), .heading(level: 2, runs: [.text("Heading")]),
            .paragraph([.text("Next\nline")]), .paragraph([.text("Last")]),
        ]),
        ("Intro\n- item\n* item\n+ item\n  •\titem", [
            .paragraph([.text("Intro")]), .listItem(marker: "•", depth: 0, runs: [.text("item")]),
            .listItem(marker: "•", depth: 0, runs: [.text("item")]),
            .listItem(marker: "•", depth: 0, runs: [.text("item")]),
            .listItem(marker: "•", depth: 1, runs: [.text("item")]),
        ]),
        ("1. first\n2) second\n10. tenth", [
            .listItem(marker: "1.", depth: 0, runs: [.text("first")]),
            .listItem(marker: "2)", depth: 0, runs: [.text("second")]),
            .listItem(marker: "10.", depth: 0, runs: [.text("tenth")]),
        ]),
        ("1. Staging\n   - Restart the API\n2. Production\n   - Leave the API running", [
            .listItem(marker: "1.", depth: 0, runs: [.text("Staging")]),
            .listItem(marker: "•", depth: 1, runs: [.text("Restart the API")]),
            .listItem(marker: "2.", depth: 0, runs: [.text("Production")]),
            .listItem(marker: "•", depth: 1, runs: [.text("Leave the API running")]),
        ]),
        ("# \n- \n1.\t\n. dot\n٢) two", [.paragraph([.text("#\n-\n1.\n. dot\n٢) two")])]),
        ("- start\n  indented\ncontinued\n# End\n\nAfter", [
            .listItem(marker: "•", depth: 0, runs: [.text("start\nindented\ncontinued")]),
            .heading(level: 1, runs: [.text("End")]), .paragraph([.text("After")]),
        ]),
        ("# \(formatted)\n\(formatted)\n- \(formatted)", [
            .heading(level: 1, runs: spans), .paragraph(spans),
            .listItem(marker: "•", depth: 0, runs: spans),
        ]),
        ("- src/**/*.swift and **/*.md\n\n*end\nhere*\n`a\nb`\n**a\nb**", [
            .listItem(marker: "•", depth: 0, runs: [.text("src/**/*.swift and **/*.md")]),
            .paragraph([.text("*end\nhere*\n`a\nb`\n**a\nb**")]),
        ]),
    ]
    for (source, expected) in cases {
        #expect(try BackgroundBlock.blocks(in: source) == expected, "\(source)")
    }
}

@Test func backgroundHeadingLevels() throws {
    for level in 1 ... 6 {
        let source = String(repeating: "#", count: level) + " Title"
        let heading = BackgroundBlock.heading(level: level, runs: [.text("Title")])
        #expect(try BackgroundBlock.blocks(in: source) == [heading])
    }
}

@Test func readerSummaries() throws {
    let source = try altered(mixedRequests()[1], field: "presentation", key: "lead", value: .null)
    let token = String(repeating: "a", count: 142)
    for (summary, lead) in [
        ("Only a sentence.", "Only a sentence."),
        ("First. More.", "First."),
        ("Review the design. " + String(repeating: "X", count: 831), "Review the design."),
        (token + " " + token, token + "…"),
        ("Dr. Rivera recommends option A.", "Dr. Rivera recommends option A."),
        ("Update e.g. the 404 copy.", "Update e.g. the 404 copy."),
        ("Compare vs. the baseline.", "Compare vs. the baseline."),
        ("First sentence. Second sentence.", "First sentence."),
        ("1. First step\n2. Second step", "1. First step"),
    ] {
        let request = try altered(source, field: "presentation", key: "summary",
                                  value: .string(summary))
        #expect(request.overview == [lead])
        #expect(request.backgroundText == (lead == summary ? nil : summary))
    }
}

@Test func receiptMatchesSubmittedChoiceAndSearch() throws {
    let request = try mixedRequests()[0]
    guard case let .choice(spec) = request.interaction else { throw InboxError.invalidMedia }
    let option = try #require(spec.choices.first)
    let payload = AnswerPayload.choice(ChoiceAnswer(selectedChoiceId: option.id,
                                                    customResponse: nil, scopes: ["cover"]))
    let receipt = try detail(request, payload)
    #expect(receipt.canChange)
    #expect(receipt.delivery?.unconfirmedDelivery?.label == "Delivery not confirmed")
    #expect(receipt.delivery?.unconfirmedDelivery?.symbol == "questionmark.circle")
    #expect(receipt.options.first(where: \.selected)?.estimate?.isEmpty == false)
    #expect(receipt.facts.first == option.label)
    #expect(receipt.facts.contains("Add-ons · cover"))
    #expect(receipt.options.map(\.effect) == spec.orderedChoices.map(\.effect))
    #expect(receipt.options.filter(\.selected).map(\.label) == [option.label])
    var cache = InboxCache()
    try cache.reset(snapshot([answered(request, payload)]), account: request.authority.recipientId)
    var filter = InboxFilter()
    filter.search = option.label
    #expect(InboxOrdering.project(cache, freshness: .live, filter: filter).rows.count == 1)
}

@Test func mismatchedRevisionNeverUsesNewerLabels() async throws {
    let source = try mixedRequests()[0]
    let chosen = AnswerPayload.choice(ChoiceAnswer(selectedChoiceId: "fast", customResponse: nil,
                                                   scopes: []))
    let current = try altered(answered(source, chosen), field: "revision", key: "revision",
                              value: .number(2))
    let receipt = RequestDetailPresentation(current, cache: InboxCache())
    #expect(receipt.original == nil && receipt.options.isEmpty && !receipt.canChange)
    #expect(!receipt.facts.contains("Sketch"))
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let account = AccountDirectory(root: root, accountId: source.authority.recipientId)
    let drafts = DraftFileStore(account: account)
    try drafts.remember(source)
    let cached = try await receipt.loadOriginal(for: current, drafts: drafts, transport: nil)
    #expect(cached == source)
    #expect(try drafts.load(source.identity.requestId, revision: 1) == nil)
    let resolved = RequestDetailPresentation(current, cache: InboxCache(), revision: cached)
    #expect(resolved.facts.first == "Sketch")
    let wrong = try altered(source, field: "identity", key: "projectId", value: .string("other"))
    let rejected = RequestDetailPresentation(current, cache: InboxCache(), revision: wrong)
    #expect(rejected.original == nil)
    let otherId = try altered(current, field: "identity", key: "requestId", value: .string("other"))
    let missing = RequestDetailPresentation(otherId, cache: InboxCache())
    #expect(missing.status == .unavailable && missing.facts.isEmpty)
}

@Test func textAndPermissionReceiptsKeepTheSubmittedTerms() throws {
    let requests = try mixedRequests()
    let text = try detail(requests[1], .respond("  keep\nthese lines  ", wrapUp: true))
    #expect(text.facts == ["  keep\nthese lines  ", "Wrap up"])
    let artifact = RequestDetailPresentation(requests[2], cache: InboxCache())
    #expect(!artifact.canChange && !artifact.facts.isEmpty)
    let request = try permissionWithOpaqueIds()
    guard case let .permission(spec) = request.interaction else { throw InboxError.invalidMedia }
    let approval = try Approval(batchId: spec.batchId, batchRevision: spec.batchRevision,
                                batchDigest: spec.batchDigest, totalCap: spec.totalCap,
                                expiresAt: #require(request.revision.expiresAt))
    let grant = try detail(request, .permission(PermissionAnswer(decision: .approve(approval))))
    #expect(!grant.canChange)
    #expect(grant.facts.contains("Payer · \(spec.payer)"))
    #expect(grant.facts.contains("Vendor · \(spec.vendor)"))
    #expect(grant.facts.first == "Authorized once · $10.00")
    #expect(grant.facts.contains("Action · \(spec.action)"))
    #expect(grant.facts.contains("\(spec.quantity) × \(spec.unit)"))
    #expect(grant.facts.contains("Total cap · $10.00"))
    #expect(grant.facts.contains("Fees included in limits"))
    #expect(grant.facts.contains("Retries · No retries"))
    let refusal = try detail(request, .permission(PermissionAnswer(decision: .decline)))
    #expect(refusal.facts.first == "Declined")
    #expect(!refusal.canChange)
    for facts in [grant.facts, refusal.facts] {
        #expect(facts.contains("Executor · \(spec.executorId)"))
        #expect(facts.contains("If declined · \(spec.refusalOutcome)"))
        #expect(facts.contains("Project · \(request.presentation.projectDisplay)"))
        #expect(facts.contains("Expires \(approval.expiresAt.date.inboxTimestamp)"))
        let text = facts.joined(separator: "\n")
        for raw in ["sha256:", "prj_", "req_", "batch_", approval.expiresAt.stringValue] {
            #expect(!text.contains(raw))
        }
    }
    var cache = InboxCache()
    let submission = try #require(grant.record?.submission)
    cache.journal = [PendingSubmission(operation: .answer(submission))]
    let uncertain = RequestDetailPresentation(
        request,
        cache: cache,
        now: request.revision.receivedAt.date
    )
    #expect(uncertain.status == .confirmation && uncertain.status.needsRefresh)
    #expect(uncertain.status.section == .answered && !uncertain.canChange)
}

@Test func subsetAndBuildReceiptsPreserveRecheckAndScreenshot() throws {
    let requests = try mixedRequests()
    guard case let .subset(spec) = requests[4].interaction else { throw InboxError.invalidMedia }
    let first = try #require(spec.items.first)
    let subset = try detail(requests[4], .subset(SubsetAnswer(selectedItemIds: [first.id],
                                                              permittedAction: .recheck)))
    #expect(subset.facts.contains("Recheck only"))
    #expect(subset.facts.contains(first.paths.joined(separator: ", ")))
    #expect(subset.options.filter(\.selected).count == 1)
    let build = try buildAnswer(requests[7])
    let checked = try detail(requests[7], .buildCheck(build))
    #expect(checked.facts.contains("Map loads"))
    #expect(checked.original?.searchableAnswer.contains("Map loads") == true)
    #expect(checked.facts.contains("Observed build 12.4"))
    let shot = try #require(build.checks.first?.attachmentIds.first)
    #expect(checked.facts.contains("Screenshot attached"))
    #expect(!checked.facts.contains { $0.contains(shot.stringValue) })
}

@Test func studyReceiptsUseOnlyBlindLabelsAndSubmittedNotes() throws {
    let requests = try mixedRequests()
    let rank = try detail(requests[5], .rank(rankAnswer(requests[5])))
    #expect(rank.facts.contains { $0.contains(" → ") })
    #expect(rank.facts.contains { $0.contains("1200 ms · Clipped intro") })
    let rate = try detail(requests[6], .rate(rateAnswer(requests[6])))
    #expect(rate.facts.contains("Stopped after one clip"))
    #expect(rate.facts.contains("Stopped early · Partial ratings"))
    #expect(rate.facts.contains { $0.contains("Blind Study · Sample A") })
    #expect(rate.original?.searchableAnswer.isEmpty == true)
}

@Test func terminalStateWinsOverQueuedWorkWithoutImplyingConsent() throws {
    let source = try mixedRequests()[1]
    let sent = try answered(source, .respond("local"))
    let record = try #require(sent.recordedAnswer)
    var cache = InboxCache()
    cache.journal = [PendingSubmission(operation: .answer(record.submission))]
    let cases: [(RequestState, InboxStatus)] = [
        (.expired, .expired), (.cancelled, .cancelled), (.superseded, .replaced),
        (.handledElsewhere, .handled),
    ]
    for (state, status) in cases {
        let receipt = RequestDetailPresentation(source.updating(state), cache: cache)
        #expect(receipt.status == status && !receipt.canChange)
        #expect(receipt.heading == "No answer recorded" && receipt.localFacts == ["local"])
    }
    #expect(RequestDetailPresentation(source, cache: cache).status == .pending)
    let change = AnswerCorrection(supersedesEventId: record.eventId, submission: record.submission)
    cache.journal = [PendingSubmission(operation: .correct(change))]
    #expect(RequestDetailPresentation(sent, cache: cache).status == .correction)
    let expiring = try altered(source, field: "revision", key: "expiresAt",
                               value: .string("2026-06-10T12:00:00Z"))
    let expired = RequestDetailPresentation(expiring.updating(.waitingForReply), cache: cache,
                                            now: .distantFuture)
    #expect(expired.status == .expired)
    let committed = try RequestDetailPresentation(answered(expiring, .respond("confirmed")),
                                                  cache: InboxCache(), now: .distantFuture)
    #expect(committed.facts == ["confirmed"] && !committed.canChange)
}
