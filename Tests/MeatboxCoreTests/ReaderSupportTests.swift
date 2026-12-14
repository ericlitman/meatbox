import Foundation
@testable import MeatboxCore
import Testing

@Test func appLinkFollowsContractValidation() throws {
    let row = try fixture("build-check.json", as: [JSONValue].self)[0]
    guard case var .object(interaction) = row["request"]?["interaction"] else {
        throw ContractError.invalid("interaction")
    }
    let links = [
        ("https://testflight.apple.com/join/a", true), ("ITMS-BETA://beta.apple.com/a", true),
        ("https://user:pass@example.org", false), ("https://a@b@example.org", false),
        ("http://example.org", false), ("ftp://example.org", false),
        ("https://example.org:", false), ("https://", false),
    ]
    for (link, valid) in links {
        interaction["appLinkUrl"] = .string(link)
        let spec = try JSONDecoder().decode(BuildCheckSpec.self,
                                            from: JSONEncoder().encode(interaction))
        #expect(spec.appLink?.absoluteString == (valid ? link : nil), "\(link)")
    }
}

@Test func textPreviewStopsAtUTF8Boundary() throws {
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appending(component: "note.txt")
    let text = "ab\u{1F600}e\u{301}"
    try Data(text.utf8).write(to: file)
    for limit in 0 ... text.utf8.count + 1 {
        let preview = try #require(try TextPreview(contentsOf: file, byteLimit: limit))
        #expect(preview.truncated == (limit < text.utf8.count))
        #expect(text.utf8.starts(with: preview.text.utf8))
        #expect(preview.text.utf8.count > limit - 4)
    }
    try Data([0x61, 0xFF, 0x62]).write(to: file)
    #expect(try TextPreview(contentsOf: file) == nil)
}
