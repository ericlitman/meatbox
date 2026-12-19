import Foundation
@testable import MeatboxCore
import Testing

struct PairingHostTests {
    @Test(arguments: [
        ("host-a", "a1b2c3d4-0000-4000-8000-000000000001", "host-a"),
        ("  host-a \n", "a1b2c3d4-0000-4000-8000-000000000001", "host-a"),
        ("   ", "a1b2c3d4-0000-4000-8000-000000000001", "a1b2c3d4"),
        ("", "a1b2c3d4-0000-4000-8000-000000000001", "a1b2c3d4"),
        (nil, "a1b2c3d4-0000-4000-8000-000000000001", "a1b2c3d4"),
        (nil, "short", "short"),
    ])
    func hostNameFallback(label: String?, environment: String, expected: String) {
        #expect(PairingHost(label: label).name(environment: environment) == expected)
    }
}

#if os(macOS)
    struct PublisherPreselectionTests {
        struct Case: Sendable {
            let name: String
            let host: String
            let selection: T3Selection?
            let projectRule: T3Selection?
            let instances: [String: String]
            let revoked: Bool
            let available: Set<String>
            let expected: Set<String>
        }

        private static let cases: [Case] = [
            Case(
                name: "unrestricted host and nil global rule selects all available",
                host: "host-a",
                selection: .all(excluding: []),
                projectRule: nil,
                instances: ["inst-a": "p1"],
                revoked: false,
                available: ["p1", "p2", "p3"],
                expected: ["p1", "p2", "p3"]
            ),
            Case(
                name: "unrestricted host and unrestricted global rule selects all available",
                host: "host-a",
                selection: .all(excluding: []),
                projectRule: .all(excluding: []),
                instances: ["inst-a": "p1"],
                revoked: false,
                available: ["p1", "p2", "p3"],
                expected: ["p1", "p2", "p3"]
            ),
            Case(
                name: "unrestricted host with cross-host global exclusion uses mapped instances",
                host: "host-a",
                selection: .all(excluding: []),
                projectRule: .all(excluding: ["repo:excluded-elsewhere"]),
                instances: ["inst-a": "p1", "inst-b": "p2"],
                revoked: false,
                available: ["p1", "p2", "p3"],
                expected: ["p1", "p2"]
            ),
            Case(
                name: "unrestricted host with selected global rule uses mapped instances",
                host: "host-a",
                selection: .all(excluding: []),
                projectRule: .selected(["repo:a"]),
                instances: ["inst-a": "p1"],
                revoked: false,
                available: ["p1", "p2"],
                expected: ["p1"]
            ),
            Case(
                name: "selected host filters out stale mappings",
                host: "host-a",
                selection: .selected(["inst-a"]),
                projectRule: .selected(["repo:a"]),
                instances: ["inst-a": "p1", "inst-stale": "p2"],
                revoked: false,
                available: ["p1", "p2", "p3"],
                expected: ["p1"]
            ),
            Case(
                name: "duplicate mapped project IDs collapse to unique set",
                host: "host-a",
                selection: .selected(["inst-a", "inst-b"]),
                projectRule: nil,
                instances: ["inst-a": "p1", "inst-b": "p1"],
                revoked: false,
                available: ["p1", "p2"],
                expected: ["p1"]
            ),
            Case(
                name: "empty intersection with available returns empty",
                host: "host-a",
                selection: .selected(["inst-a"]),
                projectRule: nil,
                instances: ["inst-a": "p9"],
                revoked: false,
                available: ["p1", "p2"],
                expected: []
            ),
            Case(
                name: "missing host returns empty",
                host: "unknown",
                selection: nil,
                projectRule: nil,
                instances: ["inst-a": "p1"],
                revoked: false,
                available: ["p1", "p2"],
                expected: []
            ),
            Case(
                name: "revoked host returns empty",
                host: "host-a",
                selection: .all(excluding: []),
                projectRule: nil,
                instances: ["inst-a": "p1"],
                revoked: true,
                available: ["p1", "p2"],
                expected: []
            ),
        ]

        @Test(arguments: cases)
        func publisherProjects(_ item: Case) {
            var record = T3Record()
            record.projectRule = item.projectRule
            if let selection = item.selection {
                record.selections[item.host] = selection
            }
            record.projects.instances[item.host] = item.instances
            if item.revoked {
                record.hosts[item.host] = T3Host(
                    installation: "inst", credential: "cred", revoked: true
                )
            }
            #expect(
                record.publisherProjects(item.host, available: item.available) == item.expected,
                "\(item.name)"
            )
        }

        @Test func legacyRecordWithoutLabelsDecodes() throws {
            let json = """
            {"hosts":{},"selections":{"host-a":{"selected":{"_0":["a"]}}},
             "projectRule":{"selected":{"_0":["repo:a"]}},
             "projects":{"repositories":{},"instances":{"host-a":{"a":"p1"}},
             "applied":{},"knownIDs":["repo:a"]}}
            """
            let record = try JSONDecoder().decode(T3Record.self, from: Data(json.utf8))
            #expect(record.labels == nil)
            #expect(record.publisherProjects("host-a", available: ["p1", "p2"]) == ["p1"])
        }

        @Test func pairingHostReadsMissingCorruptAndSavedRecords() throws {
            let folder = URL.temporaryDirectory.appending(component: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let missing = folder.appending(component: "missing.json")
            #expect(
                T3Integration.pairingHost("host-a", available: ["p1", "p2"], file: missing)
                    == PairingHost()
            )

            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let corrupt = folder.appending(component: "corrupt.json")
            try Data("not json".utf8).write(to: corrupt)
            #expect(
                T3Integration.pairingHost("host-a", available: ["p1", "p2"], file: corrupt)
                    == PairingHost()
            )

            var record = T3Record()
            record.labels = ["env-1": "host-a"]
            record.selections["env-1"] = .selected(["inst-a"])
            record.projects.instances["env-1"] = ["inst-a": "p1", "inst-stale": "p2"]
            let saved = folder.appending(component: "saved.json")
            try record.save(saved)
            #expect(
                T3Integration.pairingHost("env-1", available: ["p1", "p2"], file: saved)
                    == PairingHost(label: "host-a", selected: ["p1"])
            )
        }
    }
#endif
