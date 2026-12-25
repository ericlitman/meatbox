import Foundation
@testable import MeatboxCore
import Testing

private struct Stored {
    var revision: UInt32
    var afters: [String]
    var pairs = ["phone"]
    var state = RequestState.open
    var clarifications: [Clarification] = []
    var summary: String?

    func request() throws -> DecisionRequest {
        let items = try zip(pairs, afters).flatMap { pair, hash in
            try [image("\(pair)-before"), image("\(pair)-after", hash: hash)]
        }
        let compared = try pairs.map { pair in
            try ComparisonPair(id: pair, name: pair,
                               beforeAttachmentId: AttachmentId("\(pair)-before"),
                               afterAttachmentId: AttachmentId("\(pair)-after"),
                               isException: false, exceptionSummary: nil)
        }
        let base = try MeatboxCoreTests.request(
            spec([choice("accept", [])], pairs: afters.isEmpty ? nil : compared),
            Evidence(declaredItemCount: nil, attachments: items), revision: revision, state: state
        )
        let current = base.revision
        return DecisionRequest(
            schemaVersion: 1, requiredFeatures: [], identity: base.identity,
            revision: Revision(revision: revision, state: state, receivedAt: current.receivedAt,
                               updatedAt: current.updatedAt, expiresAt: nil,
                               contentDigest: current.contentDigest, changeSummary: summary,
                               invalidatedIds: nil),
            presentation: base.presentation, evidence: base.evidence, authority: base.authority,
            returnRoute: base.returnRoute, interaction: base.interaction,
            clarifications: clarifications, outcome: nil
        )
    }
}

private func asked(
    _ revision: UInt32, on hash: String = "b", reply: String? = nil, answers: [MarkAnswer] = []
) throws -> Clarification {
    let mark = try ImageMark(number: 1, attachmentId: AttachmentId("phone-after"),
                             attachmentDigest: ContentDigest("sha256:"
                                 + String(repeating: hash, count: 64)),
                             area: .point(.center), note: "Wider")
    return try Clarification(
        question: ClarificationQuestion(requestId: RequestId("request"), baseRevision: revision,
                                        text: "", marks: [mark]),
        reply: reply.map {
            try ClarificationReply(questionEventId: EventId("event"), text: $0,
                                   markAnswers: answers)
        }
    )
}

private struct Row {
    let name: String
    var history: [Stored] = []
    let current: Stored
    var revisions: [UInt32] = [1]
    var answers: [[String?]] = [[]]
    var marks = [0]
}

private func imageRows() -> [Row] {
    let two = ["phone", "desktop"]
    return [
        Row(name: "one revision", current: Stored(revision: 1, afters: ["b"])),
        Row(name: "no manifest", current: Stored(revision: 1, afters: []), revisions: [],
            answers: [], marks: []),
        Row(name: "staged revision", history: [Stored(revision: 1, afters: ["b"], state: .staged)],
            current: Stored(revision: 2, afters: ["c"]), revisions: [2]),
        Row(name: "earlier revision without a manifest", history: [Stored(revision: 1, afters: [])],
            current: Stored(revision: 2, afters: ["c"]), revisions: [2]),
        Row(name: "reworded with the same image",
            history: [Stored(revision: 1, afters: ["b"]), Stored(revision: 2, afters: ["b"])],
            current: Stored(revision: 3, afters: ["c"]), revisions: [2, 3], answers: [[], []],
            marks: [0, 0]),
        Row(name: "back to the first image",
            history: [Stored(revision: 1, afters: ["b"]), Stored(revision: 2, afters: ["c"])],
            current: Stored(revision: 3, afters: ["b"]), revisions: [1, 2, 3],
            answers: [[], [], []], marks: [0, 0, 0]),
        Row(name: "one of several pairs changes",
            history: [Stored(revision: 1, afters: ["b", "c"], pairs: two)],
            current: Stored(revision: 2, afters: ["b", "d"], pairs: two), revisions: [1, 2],
            answers: [[], []], marks: [0, 0]),
        Row(name: "renamed single pair",
            history: [Stored(revision: 1, afters: ["b"], pairs: ["mobile"])],
            current: Stored(revision: 2, afters: ["c"]), revisions: [1, 2], answers: [[], []],
            marks: [0, 0]),
    ]
}

private func answerRows() throws -> [Row] {
    let open = try asked(1)
    let done = [MarkAnswer(number: 1, text: "Done")]
    let answered = try asked(1, reply: "Redrawn", answers: done)
    let late = try asked(2, on: "c")
    return [
        Row(name: "two redraws",
            history: [Stored(revision: 1, afters: ["b"]),
                      Stored(revision: 2, afters: ["c"], clarifications: [answered])],
            current: Stored(revision: 3, afters: ["d"], clarifications: [answered]),
            revisions: [1, 2, 3], answers: [["Done"], ["Done"], []], marks: [1, 0, 0]),
        Row(name: "late redraw with a second question open",
            history: [Stored(revision: 1, afters: ["b"], clarifications: [open]),
                      Stored(revision: 2, afters: ["c"], clarifications: [open, late])],
            current: Stored(revision: 3, afters: ["d"], clarifications: [answered, late]),
            revisions: [1, 2, 3], answers: [["Done"], [], ["Done"]], marks: [1, 1, 0]),
        Row(name: "text reply without a new image",
            current: Stored(revision: 1, afters: ["b"], clarifications: [answered]),
            answers: [["Done"]], marks: [1]),
    ]
}

@Test func comparisonVersionsFollowPublishedRedraws() throws {
    for row in try imageRows() + answerRows() {
        let current = try row.current.request()
        let versions = try current.versions(from: row.history.map { try $0.request() } + [current])
        #expect(versions.map(\.revision) == row.revisions, "\(row.name)")
        #expect(versions.map(\.number) == row.revisions.indices.map { $0 + 1 }, "\(row.name)")
        #expect(versions.map { $0.exchanges.flatMap(\.marks).map(\.answer) } == row.answers,
                "\(row.name)")
        #expect(versions.map(\.marks.count) == row.marks, "\(row.name)")
        guard case let .choice(spec) = current.interaction else { continue }
        for version in versions {
            let stored = row.history.first { $0.revision == version.revision } ?? row.current
            for (offset, pair) in (spec.comparisonManifest?.pairs ?? []).enumerated() {
                let shown = version.after(for: pair)
                #expect(shown?.id.stringValue.hasSuffix("@\(version.revision)") == true,
                        "\(row.name)")
                #expect(try shown?.availability
                    == image("shown", hash: stored.afters[offset]).availability, "\(row.name)")
            }
        }
    }
}

@Test(arguments: ["Redrawn", " Redrawn\n", "Moved it", " "], ["Redrawn", nil])
func replyTextRepeatsNoSummary(reply: String, summary: String?) throws {
    let shown = reply == " " || (summary != nil && reply != "Moved it") ? nil : reply
    let clarification = try asked(1, reply: reply,
                                  answers: [MarkAnswer(number: 1, text: "Done")])
    let current = try Stored(revision: 2, afters: ["b"], clarifications: [clarification],
                             summary: summary).request()
    #expect(clarification.reply.flatMap(current.visibleReplyText) == shown)
    #expect(clarification.reply
        .map(current.replyLines) == ["1 · Done"] + (shown.map { [$0] } ?? []))
    #expect(current.versions(from: []).first?.exchanges.first?.reply == shown)
}
