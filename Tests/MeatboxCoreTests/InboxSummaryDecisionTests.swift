import Foundation
@testable import MeatboxCore
import Testing

private struct SummaryDecisionCase {
    let name: String
    let request: DecisionRequest
    let expectedText: String

    init(_ name: String, _ request: DecisionRequest, expectedText: String) {
        self.name = name
        self.request = request
        self.expectedText = expectedText
    }
}

private enum SummaryDecisionFixtures {
    static let fourLineSearch = "Decide if the record page should get the six proposed visual " +
        "changes: protocol search field, grouped sessions, toolbar export button, enlarged " +
        "chart, kept filters, or reworked design"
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

    static func row(
        for request: DecisionRequest,
        now: Date = .distantPast
    ) throws -> PendingDecisionSummary {
        var cache = InboxCache()
        try cache.reset(snapshot([request]), account: request.authority.recipientId)
        let projection = InboxOrdering.project(cache, freshness: .live, now: now)
        return try #require(projection.rows.first)
    }

    static func choiceCard(
        id: String,
        labels: [String],
        question: String,
        title: String? = nil,
        lead: String? = nil,
        summary: String? = nil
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
        return try altered(request, field: "interaction", key: "choices", value: .array(choices))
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
        let search = try choiceCard(
            id: "search", labels: ["Approve all six", "Keep the filters", "Rework"],
            question: "Should the record page get the six proposed visual changes?",
            title: "Record page design",
            lead: "Short background lead.",
            summary: "Short background summary."
        )
        let titledOverflow = try choiceCard(
            id: "titled-overflow", labels: ["Approve", "Reject"],
            question: fourLineSearch,
            title: "Record page design",
            lead: "Short background lead that must not replace an unseen question.",
            summary: "Short summary that must not replace an unseen question."
        )
        let untitledLead = try choiceCard(
            id: "untitled-cover", labels: ["Coastal Light", "Orchard", "Night ferry"],
            question: "Which palette should we use for the cover?",
            lead: "Choose the colors for the first print proof."
        )
        let untitledSummary = try choiceCard(
            id: "untitled-summary", labels: ["Approve", "Reject"],
            question: "Use the revised index?",
            lead: overlongLead,
            summary: "Adds chapter numbers to every entry."
        )
        let raw404 = try choiceCard(
            id: "raw-404", labels: ["approve", "reject"],
            question: "Replace the raw 404 page?", lead: overlongLead, summary: summary850
        )
        return [
            .init("titled choice shows question verbatim", search,
                  expectedText: "Should the record page get the six proposed visual changes?"),
            .init("titled choice with >3-line question skips background to action line",
                  titledOverflow, expectedText: "Choose from 2 options"),
            .init("untitled choice shows fitting lead", untitledLead,
                  expectedText: "Choose the colors for the first print proof."),
            .init("untitled choice with >3-line lead falls back to fitting summary",
                  untitledSummary, expectedText: "Adds chapter numbers to every entry."),
            .init("untitled choice with >3-line lead and summary falls back to action line",
                  raw404, expectedText: "Choose from 2 options"),
        ]
    }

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
            .init("thumbs rate", thumbs,
                  expectedText: "How readable is each harbor drawing at phone size?"),
            .init("folders subset", folders, expectedText: foldersQuestion),
            .init("covers rank", covers,
                  expectedText: "Which cover direction suits the spring catalog?"),
            .init("caption response", caption,
                  expectedText: "What should the caption under the coastal survey map say?"),
            .init("offline buildCheck", offline,
                  expectedText: "Do offline notes survive a restart and send once?"),
            .init("artifact", artifact, expectedText: "Review the revised field notes?"),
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
                  expectedText: "Rank 2 blind sets"),
            .init("blinded rate hides question lead summary and labels", blindRate,
                  expectedText: "Rate 4 items"),
            .init("permission keeps task and vendor without spending cap", mixed[3],
                  expectedText: "Record eight takes · Studio"),
        ]
    }
}

@Test func summaryDecisionTable() throws {
    let cases = try SummaryDecisionFixtures.choiceCases() + SummaryDecisionFixtures.nonChoiceCases()
    for item in cases {
        let row = try SummaryDecisionFixtures.row(for: item.request)
        let fallback = InboxSummaryInput(row, request: item.request).fallback
        #expect(fallback == item.expectedText, "\(item.name)")
        if row.kind != .permission {
            #expect(SummaryGrounding.lineCount(fallback) <= 3, "\(item.name) lines")
        }
        let displayed = InboxRowSummaries.text(for: row, request: item.request)
        let expectedDisplayed: String? = row.section == .toAnswer ? item.expectedText : nil
        #expect(displayed == expectedDisplayed, "\(item.name) row summary")
    }
    let openRow = try SummaryDecisionFixtures.row(for: #require(cases.first).request)
    #expect(InboxRowSummaries.text(for: openRow, request: nil) == "Short background summary.")
    let permRequest = try #require(cases.last).request
    let permRow = try SummaryDecisionFixtures.row(for: permRequest)
    #expect(InboxRowSummaries.text(for: permRow, request: nil) == InboxSummaryInput.spendingAction)
    let expiredRow = try SummaryDecisionFixtures.row(for: permRequest, now: .distantFuture)
    #expect(InboxRowSummaries.text(for: expiredRow, request: permRequest) == nil)
    #expect(SummaryGrounding.lineCount("") == 0)
    #expect(SummaryGrounding.lineCount(SummaryDecisionFixtures.fourLineSearch) == 4)
    #expect(SummaryGrounding.groundedFallback(
        title: "Replace the raw 404 page?",
        candidates: [SummaryDecisionFixtures.summary850],
        action: InboxSummaryInput.genericAction
    ) == InboxSummaryInput.genericAction)
    #expect(SummaryGrounding.duplicates("Approve proof.", "  approve proof "))
    #expect(!SummaryGrounding.duplicates("Build (A)", "Build A"))
}
