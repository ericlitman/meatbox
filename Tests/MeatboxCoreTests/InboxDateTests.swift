import Foundation
@testable import MeatboxCore
import Testing

@Test func inboxDatesUseLocalDaysAndOmitSeconds() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(secondsFromGMT: -18000))
    let now = try Date("2026-01-02T04:00:00Z", strategy: .iso8601)
    func render(_ stamp: String, _ kind: InboxDate) throws -> String {
        try kind.string(Date(stamp, strategy: .iso8601), now: now, calendar: calendar,
                        locale: Locale(identifier: "en_US"))
            .replacingOccurrences(of: "\u{202F}", with: " ")
    }
    #expect(try render("2026-01-01T13:01:59Z", .row) == "Today, 8:01 AM")
    #expect(try render("2026-01-01T04:01:59Z", .row) == "Yesterday, 11:01 PM")
    #expect(try render("2025-12-20T13:01:59Z", .row) == "Dec 20, 2025")
    #expect(try render("2026-01-01T13:01:59Z", .detail) == "Jan 1 at 8:01 AM")
    #expect(try render("2025-12-20T13:01:59Z", .detail) == "Dec 20, 2025 at 8:01 AM")
}

@Test func projectPaletteUsesStableIdentity() throws {
    for (key, index) in [("north-coast", 3), ("fieldwork", 2), ("atelier", 7)] {
        let id = try ProjectId(key)
        #expect(ProjectMark(id: id, name: key).paletteIndex == index)
        #expect(ProjectMark(id: id, name: "Renamed").paletteIndex == index)
    }
}

@Test func serverDisplayKeepsPortAndPathWithoutScheme() throws {
    let cases = [
        ("https://example.invalid:7420/inbox", "example.invalid:7420/inbox"),
        ("https://example.invalid/team-a", "example.invalid/team-a"),
        ("https://example.invalid/team-b/", "example.invalid/team-b"),
        ("https://example.invalid/", "example.invalid"),
        ("http://127.0.0.1:7420", "127.0.0.1:7420"),
    ]
    for (raw, shown) in cases {
        #expect(try #require(URL(string: raw)).serverHost == shown)
    }
}

@Test func serverAddressDistinguishesHTTPFromHTTPS() throws {
    let secure = try #require(URL(string: "https://example.invalid:7420/inbox/"))
    let plain = try #require(URL(string: "http://example.invalid:7420/inbox"))
    #expect(secure.serverAddress == "https://example.invalid:7420/inbox")
    #expect(plain.serverAddress == "http://example.invalid:7420/inbox")
    #expect(secure.serverHost == plain.serverHost)
}
