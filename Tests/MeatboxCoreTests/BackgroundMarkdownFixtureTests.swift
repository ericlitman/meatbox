import Foundation
@testable import MeatboxCore
import Testing

private struct BackgroundFixture: Decodable {
    let input: String
    let runs: [BackgroundFixtureRun]
    let visible: String
}

private enum BackgroundFixtureRun: Decodable {
    case text(String), code(String), strong([BackgroundFixtureRun]),
         emphasis([BackgroundFixtureRun])
    case link(label: String, destination: String)

    private enum Keys: String, CodingKey { case text, code, strong, emphasis, link }
    private struct Link: Decodable { let label: String; let destination: String }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        if let value = try container.decodeIfPresent(String.self, forKey: .text) {
            self = .text(value)
        } else if let value = try container.decodeIfPresent(String.self, forKey: .code) {
            self = .code(value)
        } else if let value = try container.decodeIfPresent(
            [BackgroundFixtureRun].self,
            forKey: .strong
        ) {
            self = .strong(value)
        } else if let value = try container.decodeIfPresent(
            [BackgroundFixtureRun].self,
            forKey: .emphasis
        ) {
            self = .emphasis(value)
        } else {
            let value = try container.decode(Link.self, forKey: .link)
            self = .link(label: value.label, destination: value.destination)
        }
    }
}

private func backgroundRun(_ fixture: BackgroundFixtureRun) throws -> BackgroundRun {
    switch fixture {
    case let .text(value): .text(value)
    case let .code(value): .code(value)
    case let .strong(runs): try .strong(runs.map(backgroundRun))
    case let .emphasis(runs): try .emphasis(runs.map(backgroundRun))
    case let .link(label, destination):
        try .link(label: label, destination: #require(URL(string: destination)))
    }
}

@Test func backgroundMarkdownFixtureMatchesReader() throws {
    let path = contractRoot
        .appending(path: "fixtures/synthetic/contract/v1/background-markdown.json")
    let fixtures = try JSONDecoder().decode([BackgroundFixture].self, from: Data(contentsOf: path))
    for fixture in fixtures {
        let runs = try fixture.runs.map(backgroundRun)
        #expect(BackgroundBlock.blocks(in: fixture.input) == [.paragraph(runs)])
        #expect(runs.visibleText == fixture.visible)
    }
}
