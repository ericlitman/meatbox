import CryptoKit
import Foundation
import MeatboxCore
import Testing

let contractRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
let fixtureFolder = contractRoot.appending(path: "fixtures/synthetic/contract/v1")

func fixture<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
    try JSONDecoder().decode(type, from: Data(contentsOf: fixtureFolder.appending(path: name)))
}

struct FixtureRow: Decodable {
    let request: VersionedDecisionRequest
    let submissions: [AnswerSubmission]
    let event: EventEnvelope?
    let acks: [EventAcknowledgement]?
    let update: RevisionUpdate?
    let cancellation: CancellationRequest?
    let correction: AnswerCorrection?
    let draft: DraftState?
    let replacementDigest: ContentDigest?
}

private struct Manifest: Decodable {
    let now: Timestamp
    let files: [Entry]
    struct Entry: Decodable {
        let file: String
        let expected: [Expected]
    }

    struct Expected: Decodable {
        let publish: [String]
        let support: [String]
        let answers: [[String]]
        let ackCodes: [[String]]?
        let staleDraft: Bool?
    }
}

private struct RustResult: Decodable {
    let request: JSONValue
    let digest: ContentDigest?
    let validation: [Rejection]
    let writeSupport: [Rejection]
    let submissions: JSONValue
    let answers: [[Rejection]]

    struct Rejection: Decodable { let code: String }
}

#if os(macOS)
    private func rustResults(_ file: String, now: Timestamp) throws -> [RustResult] {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.currentDirectoryURL = contractRoot
        process.arguments = ["cargo", "run", "--quiet", "-p", "meatbox-core",
                             "--example", "contract_roundtrip", "--", now.stringValue]
        let input = try FileHandle(forReadingFrom: fixtureFolder.appending(path: file))
        defer { try? input.close() }
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return try JSONDecoder().decode([RustResult].self, from: data)
    }

    @Test func contractFixtures() throws {
        let manifest = try fixture("manifest.json", as: Manifest.self)
        for entry in manifest.files {
            let rows = try fixture(entry.file, as: [FixtureRow].self)
            let raw = try fixture(entry.file, as: [JSONValue].self)
            let rust = try rustResults(entry.file, now: manifest.now)
            try #require(rows.count == entry.expected.count && rust.count == rows.count)
            for index in rows.indices {
                let row = rows[index]
                let expected = entry.expected[index]
                let result = rust[index]
                let encoded = try JSONValue(encoding: row.request)
                #expect(result.request == encoded)
                if expected.publish != ["unknown_field"] {
                    let original = try #require(raw[index]["request"])
                    let before = try original.canonicalJSON()
                    let after = try encoded.canonicalJSON()
                    #expect(before.utf8.elementsEqual(after.utf8))
                }
                let answers = try JSONValue(encoding: row.submissions)
                #expect(result.submissions == answers)
                #expect(raw[index]["submissions"] == answers)
                #expect(result.validation.map(\.code) == expected.publish)
                #expect(result.writeSupport.map(\.code) == expected.support)
                #expect(result.answers.map { $0.map(\.code) } == expected.answers)
                let support = ContractCompatibility.checkWriteSupport(row.request)
                #expect(support.map(\.code) == expected.support)
                try verifyLifecycle(row, raw: raw[index], expected: expected)
                if case let .supported(request) = row.request {
                    try verifyAnswers(row, request: request, expected: expected, now: manifest.now)
                    if let content = try request.canonicalContent() {
                        let bytes = SHA256.hash(data: content)
                        let digest = try ContentDigest("sha256:" + bytes.map {
                            String(format: "%02x", $0)
                        }.joined())
                        #expect(result.digest == digest)
                        #expect(request.revision.contentDigest == digest)
                    } else {
                        #expect(result.digest == nil)
                    }
                }
            }
        }
    }
#endif

private func verifyAnswers(
    _ row: FixtureRow, request: DecisionRequest, expected: Manifest.Expected, now: Timestamp
) throws {
    try #require(row.submissions.count == expected.answers.count)
    for (index, submission) in row.submissions.enumerated() {
        let issues = ContractCompatibility.validateAnswerPreFlight(
            request: request, submission: submission, now: now
        )
        #expect(issues.map(\.code) == expected.answers[index])
    }
}

private func verifyLifecycle(
    _ row: FixtureRow, raw: JSONValue, expected: Manifest.Expected
) throws {
    func compare(_ value: (some Encodable)?, _ key: String) throws {
        if let value {
            let encoded = try JSONValue(encoding: value)
            #expect(encoded == raw[key])
        }
    }
    try compare(row.event, "event")
    try compare(row.acks, "acks")
    try compare(row.update, "update")
    try compare(row.cancellation, "cancellation")
    try compare(row.correction, "correction")
    try compare(row.draft, "draft")
    if let event = row.event, let acks = row.acks {
        let codes = acks.map { [event.validateAcknowledgement($0)?.code].compactMap(\.self) }
        #expect(codes == expected.ackCodes)
    }
    if let draft = row.draft, let digest = row.replacementDigest {
        let item = try #require(draft.items.first)
        #expect(item.isStale(against: digest) == expected.staleDraft)
        #expect(draft.viewedItemId != draft.selectedChoiceId)
    }
}

@Test func buildLinkOpensOnlyValidLinks() throws {
    let rows = try fixture("build-check.json", as: [JSONValue].self)
    guard case var .object(interaction) = rows[0]["request"]?["interaction"] else {
        throw ContractError.invalid("interaction")
    }
    let links = [
        ("https://testflight.apple.com/join/a", true), ("itms-beta://beta.apple.com/a", true),
        ("HTTPS://testflight.apple.com/join/a", true), ("https://user:pass@example.org", false),
        ("https://a@b@example.org", false), ("http://example.org", false),
        ("ftp://example.org", false), ("itms-beta:///bad", false), ("https://example.org:", false),
        ("ITMS-BETA://beta.apple.com/a", true),
        ("itms-beta://beta.itunes.apple.com/v1/app/1", true),
        ("https://", false),
        ("https://testflight.apple.com/join/ex ample", false),
        ("https://user@testflight.apple.com/join/example", false),
    ]
    for (link, valid) in links {
        interaction["appLinkUrl"] = .string(link)
        let data = try JSONEncoder().encode(JSONValue.object(interaction))
        let spec = try JSONDecoder().decode(BuildCheckSpec.self, from: data)
        #expect(spec.appLink?.absoluteString == (valid ? link : nil), "\(link)")
    }
}
