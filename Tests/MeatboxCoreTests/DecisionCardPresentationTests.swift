import CryptoKit
import Foundation
@testable import MeatboxCore
import Testing

struct CardFixture: Decodable {
    let request: DecisionRequest
}

let cardsFolder = contractRoot.appending(path: "fixtures/synthetic/decision-cards")

@Test func cardCompositionAndEvidenceTable() throws {
    let data = try Data(contentsOf: cardsFolder.appending(path: "inbox.json"))
    let rows = try JSONDecoder().decode([CardFixture].self, from: data)
    let expected: [String: DecisionCardPresentation.Composition] = [
        "cover": .visualAlternatives, "raw-404": .htmlBrief, "revision": .beforeAfter,
        "screens": .beforeAfter,
        "semantic": .htmlBrief, "tokens": .htmlBrief, "artwork": .htmlBrief, "legacy": .htmlBrief,
        "record": .permission, "response": .openResponse, "long": .advisoryChoice,
        "missing": .advisoryChoice, "collection": .htmlBrief,
        "cover-answered": .visualAlternatives, "raw-404-answered": .htmlBrief,
    ]
    #expect(rows.count == expected.count + 1)
    for row in rows {
        let request = row.request
        let id = request.identity.requestId.stringValue
        let detail = RequestDetailPresentation(request, cache: InboxCache())
        let card = try #require(detail.card)
        #expect(card.composition == expected[id])
        if card.composition == .htmlBrief {
            #expect(card.attachedSize(ear: 10).size(measuredHeight: 1000).height == 820)
        }
        let layout = card.evidence
        let placed = Set(layout.supplementary.map(\.id)).union(layout.comparisonIDs)
        #expect(placed == Set(request.evidence.attachments.map(\.id)))
        if id.hasSuffix("-answered") {
            #expect(detail.heading == "Your answer")
            #expect(detail.record != nil)
        }
        if id == "record" {
            let review = try PermissionReviewModel(request)
            #expect(review.rows[1].label == "Executor")
        }
        if id == "tokens" {
            let canonical = try #require(try request.canonicalContent())
            #expect(request.revision.contentDigest.stringValue ==
                "sha256:" + SHA256.hash(data: canonical).hex)
        }
        if id == "raw-404" {
            #expect(request.backgroundText?.count == 850)
            #expect(request.overview.first?.count ?? 0 < 140)
            #expect(request.presentation.ifWrong != nil && request.presentation.toUndo != nil)
        }
        try verifyBlobs(request, legacy: id == "legacy")
    }
}

@Test func specializedEvidenceAndStudyHeight() throws {
    for item in try mixedRequests().dropFirst(2) {
        let card = DecisionCardPresentation(item)
        if case .permission = item.interaction {
            continue
        }
        #expect(card.composition == nil)
        if [.rank, .rate].contains(InteractionKind(item.interaction)) {
            #expect(card.attachedSize(ear: 0).heightRange.upperBound == 820)
        }
        if item.blinded {
            let safe = card.evidence.supplementary.allSatisfy(\.blindSafe)
            #expect(safe)
        }
    }
}

@Test(arguments: ["image/png", "image/jpeg", "Video/MP4; codecs=avc1", "text/html"])
func supplementaryVisualEvidenceReservesPreview(type: String) throws {
    let items = try [image("notes", type: "text/plain"), image("preview", type: type)]
    let evidence = Evidence(declaredItemCount: nil, attachments: items)
    let card = try DecisionCardPresentation(request(spec([choice("a", [])]), evidence))
    #expect(card.attachedSize(ear: 10).heightRange.upperBound == 820)
    let height = DecisionCardPresentation.evidencePreviewHeight(
        viewport: 400, decisionEnd: 800,
        previews: [CGRect(x: 0, y: 100, width: 560, height: 320)],
        minimum: 150, maximum: 320, prioritize: card.prioritizesEvidence
    )
    #expect(height == 200)
}

@Test(arguments: ["text/plain", "text/markdown", "text/x-markdown"])
func supplementaryTextUsesOrdinaryHeight(type: String) throws {
    let file = try image("notes", type: type)
    let evidence = Evidence(declaredItemCount: nil, attachments: [file])
    let card = try DecisionCardPresentation(request(spec([choice("a", [])]), evidence))
    #expect(!card.prioritizesEvidence)
    #expect(card.attachedSize(ear: 10).heightRange == NotchGeometry.ordinaryHeightRange)
}

@Test(arguments: ["Text/Markdown; charset=utf-8", "text/x-markdown", "text/plain"])
func markdownFormatsBlocksAndLinks(type: String) throws {
    let name = type == "text/plain" ? "notes.md" : "notes"
    let item = try image(name, type: type)
    let source = "# Heading\n## Details\n### Plan\n- **First**\n* Second\n\n" +
        "[Fix ticket](https://example.org)"
    let blocks = try markdownBlocks(EvidenceText(source, item: item))
    #expect(blocks.map(markdownSummary) == [
        "heading: Heading", "subheading: Details", "subheading: Plan",
        "item 1 •: First", "item 1 •: Second", "paragraph: Fix ticket",
    ])
    #expect(blocks.last?.text.link?.absoluteString == "https://example.org")
}

@Test func markdownParsesPipeTables() throws {
    let item = try image("report", type: "text/markdown")
    let source = """
    # Summary
    | Time | Count | Note |
    | --- | ---: | :--- |
    | 1:00 | 3 | [Trace](https://example.org) |
    | 2:00 | 1 | Clean |

    Done.
    """
    let blocks = try markdownBlocks(EvidenceText(source, item: item))
    #expect(blocks.map(markdownSummary) == [
        "heading: Summary", "table: Time|Count|Note; 1:00|3|Trace; 2:00|1|Clean",
        "paragraph: Done.",
    ])
    #expect(blocks[1].rows[0][2].link?.absoluteString == "https://example.org")
}

@Test(arguments: [
    (
        "| A | B |\n| --- | --- |\n| 1 | 2 |\n\n| C | D |\n| --- | --- |\n| 3 | 4 |",
        ["table: A|B; 1|2", "table: C|D; 3|4"]
    ),
    ("| A | B |\n| --- | --- |\n| 1 | 2 |\n\nX | Y", ["table: A|B; 1|2", "paragraph: X | Y"]),
    (
        "# Steps\n```sh\n# keep this comment\n\necho ok\n```\n~~~\n- [x](y)\n~~~",
        ["heading: Steps", "codeBlock: # keep this comment\n\necho ok", "codeBlock: - [x](y)"]
    ),
    ("| Scope | Limit |\n| --- | --- |\n| A \\| B | $500 |\n| C | $100 | Extra |",
     ["table: Scope|Limit; A | B|$500; C|$100"]),
    ("```code``` text", ["paragraph: code text"]),
    ("```\n    ```\nkept\n```", ["codeBlock:     ```\nkept"]),
    ("| A | B |\n| --- | --- |\n| only |", ["table: A|B; only|"]),
    ("| A | B | C |\n| --- | --- | --- |\n| 1 |   | 3 |", ["table: A|B|C; 1||3"]),
    (
        "<div>block</div>\n\nInline <b>x</b>",
        ["paragraph: <div>block</div>", "paragraph: Inline <b>x</b>"]
    ),
    ("a\nb  \nc\n\n---\n\nd", ["paragraph: a b\nc", "paragraph: ⸻", "paragraph: d"]),
    (
        "1. one\n2. two\n   - nested\n\n   more\n3. three",
        ["item 1 1.: one", "item 1 2.: two", "item 2 •: nested", "item 1 continued: more",
         "item 1 3.: three"]
    ),
    ("- a\n\n  second\n- b", ["item 1 •: a\nsecond", "item 1 •: b"]),
])
func markdownBlockBoundaries(source: String, expected: [String]) throws {
    let item = try image("notes", type: "text/markdown")
    #expect(try markdownBlocks(EvidenceText(source, item: item)).map(markdownSummary) == expected)
}

private func markdownBlocks(_ text: EvidenceText) throws -> [EvidenceText.Block] {
    guard case let .markdown(blocks) = text else {
        throw InboxError.invalidMedia
    }
    return blocks
}

private func markdownSummary(_ block: EvidenceText.Block) -> String {
    let text = String(block.text.characters)
    switch block.kind {
    case .table:
        let lines = [block.headers] + block.rows
        return "table: " + lines.map { $0.map { String($0.characters) }.joined(separator: "|") }
            .joined(separator: "; ")
    case let .listItem(marker, depth):
        return "item \(depth) \(marker ?? "continued"): \(text)"
    default:
        return "\(block.kind): \(text)"
    }
}

@Test func plainEvidencePreservesMarkdownSyntax() throws {
    let source = "# Heading\n\n- [Fix ticket](https://example.org)\n"
    let item = try image("notes.txt", type: "text/plain")
    guard case let .plain(text) = EvidenceText(source, item: item) else {
        Issue.record("Expected verbatim text")
        return
    }
    #expect(text == source)
}

@Test(arguments: [0, 1, 2, 3, 4])
func comparisonOwnershipAndWidth(extra: Int) throws {
    let before = try image("before")
    let pair = ComparisonPair(id: "a", name: "Proof", beforeAttachmentId: before.id,
                              afterAttachmentId: nil, isException: false, exceptionSummary: nil)
    let others = try (0 ..< extra).map { try image("other-\($0)") }
    let text = try image("notes", type: "text/plain")
    let options = spec([choice("a", [before.id, text.id] + others.map(\.id)),
                        choice("b", [text.id])], pairs: [pair])
    let files = Evidence(declaredItemCount: nil, attachments: [before, text] + others)
    let card = try DecisionCardPresentation(request(options, files))
    let notes = try #require(card.evidence.choices.first { $0.id == text.id })
    #expect(notes.labels.count == 2)
    #expect(!card.evidence.comparisonIDs.contains(text.id))
    #expect(card.evidence.supplementary.isEmpty)
    for ear: CGFloat in [0, 10] {
        let size = card.attachedSize(ear: ear)
        #expect(size.body == .wide)
        #expect(size.width == [840 + 2 * ear, 904 + 2 * ear, 1104, 1104, 1104][extra])
        #expect(size.size(measuredHeight: 0).height == 480)
        #expect(size.size(measuredHeight: 1000).height == 1000)
    }
    let receipt = try DecisionCardPresentation(
        request(options, files, state: .answered)
    )
    #expect(receipt.attachedSize(ear: 0).size(measuredHeight: 1000).height == 800)
}

@Test(arguments: [640, 300], [0, 240])
func compactLongCardPreview(viewport: CGFloat, previous: CGFloat) throws {
    let brief = try desktopBriefRequest(Data("<p>Report</p>".utf8))
    let notes = try image("notes", type: "text/plain")
    let text = try request(spec([choice("a", [])]),
                           Evidence(declaredItemCount: nil, attachments: [notes]))
    for (item, expected) in [(brief, CGFloat(200)), (text, 0)] {
        let card = DecisionCardPresentation(item)
        let height = DecisionCardPresentation.evidencePreviewHeight(
            viewport: viewport, decisionEnd: 1100,
            previews: [CGRect(x: 0, y: 100, width: 390, height: previous)],
            minimum: 140, maximum: 240, prioritize: card.prioritizesEvidence
        )
        #expect(height == expected)
    }
}

@Test(arguments: [0, 149, 150, 199, 200, 219, 240, 320, 600])
func viewportBudgetDoesNotDependOnLoadedHeight(remaining: Int) {
    for height: CGFloat in [0, 150, 320] {
        let preview = CGRect(x: 0, y: 50, width: 620, height: height)
        let primary = DecisionCardPresentation.evidencePreviewHeight(
            viewport: 300 + CGFloat(remaining), decisionEnd: height + 300, previews: [preview],
            minimum: 150, maximum: 320, prioritize: true
        )
        #expect(primary == min(320, max(200, CGFloat(remaining))))
        for minimum: CGFloat in [150, 240] {
            let maximum: CGFloat = minimum == 150 ? 320 : 240
            let available = 300 + CGFloat(remaining)
            let budget = DecisionCardPresentation.evidencePreviewHeight(
                viewport: available, decisionEnd: height + 300, previews: [preview],
                minimum: minimum, maximum: maximum
            )
            #expect(budget == (CGFloat(remaining) < minimum ? 0 : min(CGFloat(remaining), maximum)))
        }
    }
}

@Test(arguments: [0, -1], [false, true])
func unmeasuredViewportKeepsMaximumPreviewHeight(viewport: CGFloat, prioritize: Bool) {
    let preview = CGRect(x: 0, y: 50, width: 620, height: 320)
    let budget = DecisionCardPresentation.evidencePreviewHeight(
        viewport: viewport, decisionEnd: 620, previews: [preview],
        minimum: 150, maximum: 320, prioritize: prioritize
    )
    #expect(budget == 320)
}

private func verifyBlobs(_ request: DecisionRequest, legacy: Bool) throws {
    for item in request.evidence.attachments {
        guard case let .present(media) = item.availability else { continue }
        let name = String(media.digest.stringValue.suffix(64))
        let bytes = try Data(contentsOf: cardsFolder.appending(path: "blobs/\(name)"))
        #expect(bytes.count == media.byteSize.value)
        #expect(SHA256.hash(data: bytes).hex == name)
        if item.isHTML {
            let policy = try WebBriefPolicy(
                request: request,
                attachmentId: item.id,
                html: bytes
            )
            #expect((policy.mode == .legacyStatic) == legacy)
        }
    }
}

@Test(arguments: [0, 560, 561, 850, 1800])
func declaredBriefWidthAndMissingChoiceEvidence(minimum: Int) throws {
    let source = try image("source", type: "text/html")
    let transcript = try image("transcript", type: "text/plain")
    let missing = try AttachmentId("unresolved")
    let options = spec([choice("a", [source.id, missing]), choice("b", [source.id])])
    let original = try request(options, Evidence(declaredItemCount: nil, attachments: []))
    guard case var .object(item) = try JSONValue(encoding: source) else {
        throw InboxError.invalidMedia
    }
    item["transcriptAttachmentId"] = .string(transcript.id.stringValue)
    item["webBrief"] = .object([
        "desktopPreferred": .bool(false), "allowedFocusIds": .array([]),
        "minimumWidthPt": .number(Decimal(minimum)),
    ])
    let files = try JSONValue.array([.object(item), JSONValue(encoding: transcript)])
    let updated = try altered(original, field: "evidence", key: "attachments", value: files)
    let card = DecisionCardPresentation(updated)
    #expect(card.evidence.choices.first?.transcript == transcript)
    #expect(card.evidence.unresolvedChoiceAttachmentIDs == [missing])
    #expect(card.evidence.supplementary.isEmpty)
    let layout = card.attachedSize(ear: 10)
    let expected: CGFloat = minimum <= 560 ? 620 : min(1104, max(840, CGFloat(minimum + 60)))
    #expect(layout.width == expected)
    #expect(layout.body == (minimum <= 560 ? .detail : .wide))
}

@Test func manifestOnlyComparisonKeepsTranscript() throws {
    let before = try image("before")
    let owned = try image("owned")
    let transcript = try image("transcript", type: "text/plain")
    let pair = ComparisonPair(id: "a", name: "Proof", beforeAttachmentId: before.id,
                              afterAttachmentId: nil, isException: false, exceptionSummary: nil)
    let options = spec([choice("a", [owned.id])], pairs: [pair])
    let original = try request(options, Evidence(declaredItemCount: nil, attachments: []))
    guard case var .object(item) = try JSONValue(encoding: before) else {
        throw InboxError.invalidMedia
    }
    item["transcriptAttachmentId"] = .string(transcript.id.stringValue)
    let files = try JSONValue.array([
        .object(item), JSONValue(encoding: owned), JSONValue(encoding: transcript),
    ])
    let updated = try altered(original, field: "evidence", key: "attachments", value: files)
    let layout = DecisionCardPresentation(updated).evidence
    #expect(layout.comparisonIDs == [before.id, owned.id])
    #expect(layout.supplementary == [transcript])
}

@Test func comparisonImagesStaySupplementaryWithoutComparison() throws {
    let before = try image("before")
    let after = try image("after", missing: true)
    let owned = try image("owned")
    let pair = ComparisonPair(id: "a", name: "Proof", beforeAttachmentId: before.id,
                              afterAttachmentId: after.id, isException: false,
                              exceptionSummary: nil)
    let files = Evidence(declaredItemCount: nil, attachments: [before, after, owned])
    let original = try request(spec([choice("a", [owned.id])], pairs: [pair]), files)
    #expect(DecisionCardPresentation(original).evidence.supplementary.isEmpty)
    let layout = DecisionCardPresentation(original, comparing: false).evidence
    #expect(layout.comparisonIDs.isEmpty)
    #expect(layout.supplementary == [before, after])
    #expect(layout.choices.map(\.item) == [owned])
}

@Test(arguments: [false, true])
func studySampleTranscriptStaysSupplementaryUnlessBlind(blind: Bool) throws {
    let study = try mixedRequests()[6]
    let notes = try image("notes", type: "application/pdf")
    let hidden = try image("hidden")
    guard case var .array(items) = try JSONValue(encoding: study.evidence.attachments),
          case var .object(first) = items[0],
          case var .object(transcript) = try JSONValue(encoding: notes)
    else { throw InboxError.invalidMedia }
    first["transcriptAttachmentId"] = .string(notes.id.stringValue)
    transcript["blindSafe"] = .bool(true)
    items[0] = .object(first)
    let files = try JSONValue.array(items + [.object(transcript), JSONValue(encoding: hidden)])
    let attached = try altered(study, field: "evidence", key: "attachments", value: files)
    let updated = try altered(attached, field: "interaction", key: "blind", value: .bool(blind))
    let layout = DecisionCardPresentation(updated).evidence
    #expect(layout.supplementary.map(\.id) == (blind ? [] : [notes.id, hidden.id]))
}

@Test(arguments: [true, false])
func everyVisibleAttachmentHasAnEvidenceSlot(comparing: Bool) throws {
    let data = try Data(contentsOf: cardsFolder.appending(path: "inbox.json"))
    let cards = try JSONDecoder().decode([CardFixture].self, from: data).map(\.request)
    for request in try cards + mixedRequests() {
        let layout = DecisionCardPresentation(request, comparing: comparing).evidence
        let visible = request.evidence.attachments.filter { !request.blinded || $0.blindSafe }
        let samples = request.receiptSamples.map(\.item.attachmentId)
        let transcripts = request.blinded ? samples.compactMap { id in
            visible.first { $0.id == id }?.transcriptAttachmentId
        } : []
        let slots = Set(layout.supplementary.map(\.id)).union(layout.comparisonIDs)
            .union(samples).union(transcripts)
            .union(layout.choices.flatMap { [$0.id] + [$0.transcript?.id].compactMap(\.self) })
        #expect(Set(visible.map(\.id)).isSubset(of: slots))
        #expect(layout.supplementary.allSatisfy { !request.blinded || $0.blindSafe })
    }
}

@Test(arguments: [(0, 960), (1000, 1064), (1800, 1200)])
func inspectorFitsDeclaredBriefWidth(minimum: CGFloat, width: CGFloat) {
    let visible = CGSize(width: 1200, height: 800)
    let size = DecisionCardPresentation.inspectorSize(minimumWidth: minimum, visible: visible)
    #expect(size == CGSize(width: width, height: 740))
}

@Test func blindEvidenceLabelsHidePublisherNames() throws {
    let brief = try image("studio-a-brief", type: "text/html")
    let sample = try image("studio-a-mix", type: "audio/wav")
    #expect(brief.visibleLabel(blind: true) == "Brief")
    #expect(sample.visibleLabel(blind: true) == "Sample")
    #expect(sample.visibleLabel(blind: false) == "studio-a-mix")
}
