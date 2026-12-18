import AppKit
import MeatboxCore

enum SetupFixtures {
    #if DEBUG
        static let enabled = CommandLine.arguments.contains("--demo-setup")

        @MainActor static func present(_ coordinator: MacAppCoordinator) {
            let args = CommandLine.arguments.drop { $0 != "--demo-setup" }.dropFirst()
            let session = coordinator.workspace.setup
            let screen = args.first ?? "single"
            let presentation = args.dropFirst().first ?? "attached"
            do {
                let local = SetupServer(
                    id: .local,
                    account: nil,
                    name: "This Mac (Laptop)",
                    ready: false
                )
                let home = try server("home", name: "Home Server", ready: true)
                let office = try server("office", name: "Office Mac", ready: false)
                session.fixtures = screen == "single" ? [local] : [home, office, local]
                session.selection = try projects()
                session.outcomes = [.configured: ["This Mac", "Home Server"],
                                    .offline: ["Office Mac"], .restricted: ["Studio"],
                                    .awaitingAuthorization: ["Travel Mac"], .failed: ["Build Mac"]]
                switch screen {
                case "picker": session.step = .projects
                case "completion", "add-device": session.step = .complete
                case "t3": session.step = .t3Approval
                case "device":
                    session.step = .deviceApproval
                    session.code = "1ABC-2345"
                    session.approving = "Office Mac"
                case "other-host":
                    session.step = .otherHost
                    session.linkedHosts = [
                        LinkedHost(id: "studio", name: "Studio", system: .linux),
                        LinkedHost(id: "travel", name: "Travel Mac", system: .mac),
                    ]
                default: break
                }
                let panel = coordinator.panel
                NSApp.activate()
                panel.visit(.setup)
                if presentation != "attached" {
                    NSApp
                        .appearance =
                        NSAppearance(named: presentation == "light" ? .aqua : .darkAqua)
                    panel.detach()
                }
                if screen == "add-device" {
                    Task { @MainActor in
                        await Task.yield()
                        session.showingCode = true
                    }
                }
            } catch { assertionFailure(String(describing: error)) }
        }

        static func offer() throws -> CreatedPairingOffer {
            let data = """
            {"pairingUri":"meatbox://demo","shortCode":"1ABC2345",
             "expiresAt":"2030-01-01T17:05:00Z"}
            """
            return try JSONDecoder().decode(CreatedPairingOffer.self, from: Data(data.utf8))
        }

        private static func server(
            _ host: String, name: String, ready: Bool
        ) throws -> SetupServer {
            guard let url = URL(string: "https://\(host).example.test:7443") else {
                throw PairingProblem.invalid
            }
            let account = try ServerAccount(
                id: AccountId(host),
                name: name,
                endpoint: url,
                key: host
            )
            return SetupServer(
                id: .remote(account.id, host),
                account: account,
                name: name,
                ready: ready
            )
        }

        private static func projects() throws -> ProjectSelection {
            let names = ["Atlas", "Blue Sky", "Compass", "Daybreak", "Echo", "Fern", "Garden",
                         "Harbor", "Ink", "Juniper", "Kite", "Library", "Meadow", "North Star",
                         "Old Town", "Pocket Notes", "Quiet Lake"]
            var rows: [String: JSONValue] = [:]
            for (index, name) in names.enumerated() {
                rows[name] = .object(["title": .string(name), "workspaceRoot": .string(name),
                                      "pinned": .bool(index < 4),
                                      "archivedAt": index >= 14 ? .string("2026-01-01") : .null])
            }
            var selection = try ProjectSelection(inventory: ["home": rows], local: "home",
                                                 home: URL.temporaryDirectory)
            selection.toggle(selection.projects[5])
            return selection
        }
    #else
        static let enabled = false
    #endif
}
