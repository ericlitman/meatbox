import CryptoKit
import Foundation
@testable import MeatboxCore
import Testing

private struct SummaryDecisionCase {
    let name: String
    let request: DecisionRequest
    let modelOutput: String?
    let expectsModel: Bool
    let expectedText: String
    let promptMustContain: [String]
    let promptMustExclude: [String]

    init(
        _ name: String,
        _ request: DecisionRequest,
        modelOutput: String? = nil,
        expectsModel: Bool,
        expectedText: String,
        contains: [String] = [],
        excludes: [String] = []
    ) {
        self.name = name
        self.request = request
        self.modelOutput = modelOutput
        self.expectsModel = expectsModel
        self.expectedText = expectedText
        promptMustContain = contains
        promptMustExclude = excludes
    }
}

private enum SummaryDecisionFixtures {
    static let searchDetails = "A protocol search field, grouped sessions, a toolbar export " +
        "button, an enlarged chart, wider rows and no filters."
    static let fourLineSearch = "Decide if the record page should get the six proposed visual " +
        "changes: protocol search field, grouped sessions, toolbar export button, enlarged " +
        "chart, kept filters, or reworked design"
    static let validSearch = "Choose between Approve all six, Keep the filters, and Rework for " +
        "the six proposed visual changes to the record page"
    static let overlongLead = String(
        repeating: "This synthetic lead explains every detail of the print proof across lines. ",
        count: 6
    )
    static let summary850 = "The missing page still shows a raw 404. The new page keeps the " +
        "status code and gives readers a way back to the index. The cover colors match the " +
        "printed edition. The heading stays short enough to read on a narrow phone. A reader " +
        "who follows a saved link can use the index to find the same chapter under its new " +
        "name. The chapter list includes the old names for the first printing. An out-of-date " +
        "link can come from a bookmark, a printed reference or a shared reading list. The " +
        "proposed page leaves the address in the browser so a reader can report which " +
        "reference failed. The index opens in the same tab. The back button returns to the " +
        "previous chapter. The proof uses one local image and system type. With images " +
        "disabled the page still shows the heading and recovery link. Review the message and " +
        "the link wording before the upcoming printing cycle."

    static func row(for request: DecisionRequest) throws -> PendingDecisionSummary {
        var cache = InboxCache()
        try cache.reset(snapshot([request]), account: request.authority.recipientId)
        return try #require(InboxOrdering.project(cache, freshness: .live).rows.first)
    }

    static func choiceCard(
        id: String,
        labels: [String],
        question: String,
        title: String? = nil,
        lead: String? = nil,
        summary: String? = nil,
        reply: String? = nil
    ) throws -> DecisionRequest {
        var copy: [String: JSONValue] = [
            "question": .string(question), "projectDisplay": .string("Atelier"),
        ]
        if let title {
            copy["title"] = .string(title)
        }
        if let lead {
            copy["lead"] = .string(lead)
        }
        if let summary {
            copy["summary"] = .string(summary)
        }
        let choices = labels.enumerated().map { index, label in
            JSONValue.object([
                "id": .string("c\(index)"), "label": .string(label),
                "effect": .string(label), "attachmentIds": .array([]),
            ])
        }
        var request = try altered(mixedRequests()[0], field: "identity", key: "requestId",
                                  value: .string(id))
        request = try altered(request, field: "presentation", value: .object(copy))
        request = try altered(request, field: "interaction", key: "choices", value: .array(choices))
        if let reply {
            let clarification: JSONValue = .object([
                "question": .object([
                    "requestId": .string(id), "baseRevision": .number(1),
                    "text": .string("Any extra context?"),
                ]),
                "reply": .object(["questionEventId": .string("q-\(id)"), "text": .string(reply)]),
            ])
            request = try altered(request, field: "clarifications", value: .array([clarification]))
        }
        return request
    }

    static func withCopy(
        _ base: DecisionRequest,
        title: String? = nil,
        question: String,
        lead: String? = nil,
        summary: String? = nil,
        blind: Bool? = nil
    ) throws -> DecisionRequest {
        var copy: [String: JSONValue] = [
            "question": .string(question), "projectDisplay": .string("Atelier"),
        ]
        if let title {
            copy["title"] = .string(title)
        }
        if let lead {
            copy["lead"] = .string(lead)
        }
        if let summary {
            copy["summary"] = .string(summary)
        }
        var request = try altered(base, field: "presentation", value: .object(copy))
        if let blind {
            request = try altered(request, field: "interaction", key: "blind", value: .bool(blind))
        }
        return request
    }

    static func choiceCases() throws -> [SummaryDecisionCase] {
        try choiceGroundingCases() + choiceFallbackCases()
    }

    private static func choiceGroundingCases() throws -> [SummaryDecisionCase] {
        let search = try choiceCard(
            id: "search", labels: ["Approve all six", "Keep the filters", "Rework"],
            question: "Should the record page get the six proposed visual changes?",
            title: "Record page design",
            lead: "Lead text that must stay out of the model prompt.",
            summary: searchDetails,
            reply: "Clarification note that must stay out of the prompt."
        )
        let short = try choiceCard(
            id: "short", labels: ["Merge", "Wait"], question: "Merge or wait?",
            title: "Branch check"
        )
        let coverChoice = try choiceCard(
            id: "cover-choice", labels: ["Title over the image", "White band"],
            question: "Which cover direction suits the spring catalog?",
            title: "Spring catalog cover"
        )
        return [
            .init("search 4-line detail list rejected", search, modelOutput: fourLineSearch,
                  expectsModel: true,
                  expectedText: "Should the record page get the six proposed visual changes?",
                  contains: [
                      "Should the record page get the six proposed visual changes?",
                      "Approve all six", "Keep the filters", "Rework",
                  ],
                  excludes: ["protocol search field", "Lead text", "Clarification note"]),
            .init("search valid choice sentence accepted", search, modelOutput: validSearch,
                  expectsModel: true, expectedText: validSearch),
            .init("search missing option rejected", search,
                  modelOutput: "Decide to approve all six or keep the filters",
                  expectsModel: true,
                  expectedText: "Should the record page get the six proposed visual changes?"),
            .init("search meta-prefix rejected", search,
                  modelOutput: "Summary: Decide to approve all six, keep the filters, or rework",
                  expectsModel: true,
                  expectedText: "Should the record page get the six proposed visual changes?"),
            .init("short invented words rejected", short,
                  modelOutput: "Merge or wait for the project update",
                  expectsModel: true, expectedText: "Merge or wait?",
                  contains: ["Merge or wait?", "Merge", "Wait"]),
            .init("invented white band with no title rejected", coverChoice,
                  modelOutput: "Decide between title over the image and white band with no title",
                  expectsModel: true,
                  expectedText: "Which cover direction suits the spring catalog?"),
        ]
    }

    private static func choiceFallbackCases() throws -> [SummaryDecisionCase] {
        let untitled = try choiceCard(
            id: "untitled-cover", labels: ["Coastal Light", "Orchard", "Night ferry"],
            question: "Which palette should we use for the cover?",
            lead: "Choose the colors for the first print proof."
        )
        let raw404 = try choiceCard(
            id: "raw-404", labels: ["approve", "reject"],
            question: "Replace the raw 404 page?", lead: overlongLead, summary: summary850
        )
        let databaseMove = try choiceCard(
            id: "migration", labels: ["Saturday night", "Monday night"],
            question: "When should we move the drawing database to the new cluster?",
            title: "Database move"
        )
        let coverAccepted = "Decide between Coastal Light, Orchard, and Night ferry for the cover"
        return [
            .init("untitled choice includes question and accepts grounded output", untitled,
                  modelOutput: coverAccepted, expectsModel: true, expectedText: coverAccepted,
                  contains: [
                      "Which palette should we use for the cover?",
                      "Coastal Light", "Orchard", "Night ferry",
                  ],
                  excludes: ["first print proof"]),
            .init("untitled choice title repeat falls back to lead", untitled,
                  modelOutput: "Which palette should we use for the cover?",
                  expectsModel: true,
                  expectedText: "Choose the colors for the first print proof."),
            .init("when question restated as whether rejected", databaseMove,
                  modelOutput: "Decide whether to move the drawing database to the new cluster " +
                      "for Saturday night or Monday night.",
                  expectsModel: true,
                  expectedText: "When should we move the drawing database to the new cluster?"),
            .init("overlong lead and 850-char summary skipped to action", raw404,
                  modelOutput: "Decide to approve or reject the replacement of the raw 404 page",
                  expectsModel: true, expectedText: "Choose from 2 options",
                  contains: ["Replace the raw 404 page?", "approve", "reject"],
                  excludes: ["missing page still shows", "across lines"]),
        ]
    }
}

private extension SummaryDecisionFixtures {
    static func nonChoiceCases() throws -> [SummaryDecisionCase] {
        try nonChoiceOpenCases() + blindedAndPermissionCases()
    }

    private static func nonChoiceOpenCases() throws -> [SummaryDecisionCase] {
        let mixed = try mixedRequests()
        let thumbs = try withCopy(
            mixed[6], title: "Harbor thumbnails",
            question: "How readable is each harbor drawing at phone size?",
            summary: "On small phones, people could not tell the drawings apart.", blind: false
        )
        let folders = try withCopy(
            mixed[4], title: "Render storage",
            question: "Which folders should we measure again before the overnight render?",
            summary: "The render needs 200 GiB. The disk has 120 GiB free."
        )
        let covers = try withCopy(
            mixed[5], title: "Spring catalog cover",
            question: "Which cover direction suits the spring catalog?",
            summary: "One puts the title over the image. The other uses a white band.", blind: false
        )
        let caption = try withCopy(
            mixed[1], title: "Survey map caption",
            question: "What should the caption under the coastal survey map say?",
            summary: "The map shows seven observation sites."
        )
        let offline = try withCopy(
            mixed[7], title: "Offline notes",
            question: "Do offline notes survive a restart and send once?"
        )
        let artifact = try withCopy(
            mixed[2], title: "Field notes",
            question: "Review the revised field notes?", summary: "Updated wording."
        )
        let foldersQuestion = "Which folders should we measure again before the overnight render?"
        return [
            .init("thumbs rate", thumbs, modelOutput: "Which two harbor drawings are identical",
                  expectsModel: false,
                  expectedText: "How readable is each harbor drawing at phone size?"),
            .init("folders subset", folders, modelOutput: "Folders with less than 120 GiB free",
                  expectsModel: false, expectedText: foldersQuestion),
            .init("covers rank", covers, modelOutput: "Rank white band with no title",
                  expectsModel: false,
                  expectedText: "Which cover direction suits the spring catalog?"),
            .init("caption response", caption, modelOutput: "Decide if caption mentions sites",
                  expectsModel: false,
                  expectedText: "What should the caption under the coastal survey map say?"),
            .init("offline buildCheck", offline, modelOutput: "Confirm note sends in airplane mode",
                  expectsModel: false,
                  expectedText: "Do offline notes survive a restart and send once?"),
            .init("artifact", artifact, modelOutput: "Invented artifact summary",
                  expectsModel: false, expectedText: "Review the revised field notes?"),
        ]
    }

    private static func blindedAndPermissionCases() throws -> [SummaryDecisionCase] {
        let mixed = try mixedRequests()
        let blindRank = try withCopy(
            mixed[5], title: "Peak charts", question: "Secret rank question",
            lead: "Secret rank lead", summary: "Secret rank summary", blind: true
        )
        let blindRate = try withCopy(
            mixed[6], title: "Audio study", question: "Secret rate question",
            lead: "Secret rate lead", summary: "Secret rate summary", blind: true
        )
        return [
            .init("blinded rank hides question lead summary and labels", blindRank,
                  modelOutput: "Secret rank question", expectsModel: false,
                  expectedText: "Rank 2 blind sets"),
            .init("blinded rate hides question lead summary and labels", blindRate,
                  modelOutput: "Secret rate question", expectsModel: false,
                  expectedText: "Rate 4 items"),
            .init("permission keeps task and vendor without spending cap", mixed[3],
                  modelOutput: "Spend up to $10", expectsModel: false,
                  expectedText: "Record eight takes · Studio"),
        ]
    }
}

@Test func summaryDecisionTable() throws {
    let cases = try SummaryDecisionFixtures.choiceCases() + SummaryDecisionFixtures.nonChoiceCases()
    for item in cases {
        let row = try SummaryDecisionFixtures.row(for: item.request)
        let input = InboxSummaryInput(row, request: item.request)
        #expect((input.prompt != nil) == item.expectsModel, "\(item.name) prompt")
        #expect((input.cacheKey != nil) == item.expectsModel, "\(item.name) cacheKey")
        if let prompt = input.prompt {
            for required in item.promptMustContain {
                #expect(prompt.contains(required), "\(item.name) missing \(required)")
            }
            for forbidden in item.promptMustExclude {
                #expect(!prompt.contains(forbidden), "\(item.name) leaked \(forbidden)")
            }
        }
        let displayed = input.resolvedSummary(modelOutput: item.modelOutput)
        #expect(displayed == item.expectedText, "\(item.name)")
        if row.kind != .permission {
            #expect(SummaryGrounding.lineCount(displayed) <= 3, "\(item.name) lines")
        }
    }
    #expect(SummaryGrounding.lineCount(SummaryDecisionFixtures.fourLineSearch) == 4)
    #expect(SummaryGrounding.groundedFallback(
        title: "Replace the raw 404 page?",
        candidates: [SummaryDecisionFixtures.summary850],
        action: InboxSummaryInput.genericAction
    ) == InboxSummaryInput.genericAction)
    let search = try #require(cases.first?.request)
    let searchRow = try SummaryDecisionFixtures.row(for: search)
    let searchInput = InboxSummaryInput(searchRow, request: search)
    let oldInstructions = """
    Rewrite the supplied request as one plain-English sentence of at most 20 words \
    stating what to decide or review, naming the options or subject as the request does. \
    Add a detail only when the context states it. Start directly with the action, never \
    with "You are asked to", "Summary", or "Summarize". Use only facts from the context, \
    do not answer the question or pick an option, and do not include prices. Return only \
    the sentence.
    """
    let oldPrompt = "Action: Choose from 3 options\n" +
        "Question: Should the record page get the six proposed visual changes?\n" +
        "\(SummaryDecisionFixtures.searchDetails.dropLast())\n" +
        "Options: Approve all six, Keep the filters, Rework\n" +
        "Clarification note that must stay out of the prompt"
    let oldDigest = SummaryGrounding.digest([
        oldInstructions, searchRow.accountId.stringValue, searchRow.id.stringValue,
        String(searchRow.expectedRevision), "Record page design", oldPrompt, "0",
    ])
    #expect(searchInput.cacheKey != nil && searchInput.cacheKey != oldDigest)
}
