#if os(macOS)
    @testable import MeatboxCore
    import Testing

    struct T3SetupTests {
        @Test(arguments: [
            (T3SetupIntent.connect, false, T3SetupIntent.Destination.installAll),
            (.connect, true, .installSaved),
            (.editProjects, false, .picker),
            (.editProjects, true, .picker),
            (.chooseServerHost, false, .hosts),
            (.chooseServerHost, true, .hosts),
        ])
        func continuation(
            intent: T3SetupIntent, registered: Bool, expected: T3SetupIntent.Destination
        ) {
            #expect(intent.destination(registered: registered) == expected)
        }

        @Test(arguments: [
            (T3Selection.all(excluding: []), "Connected · 3 hosts · All projects"),
            (.all(excluding: ["one"]), "Connected · 3 hosts · All projects except 1"),
            (.selected(["one", "two"]), "Connected · 3 hosts · 2 projects"),
            (.selected([]), "Connected · 3 hosts · 0 projects"),
        ])
        func healthy(rule: T3Selection, expected: String) {
            let health = T3Health(
                names: ["local": "This Mac", "a": "Studio", "b": "Laptop"],
                outcomes: ["local": .configured, "a": .configured],
                publishers: ["local": .enrolled, "a": .running], cleanup: [], rule: rule,
                serverHost: "server", serverStatus: .connected, serverCommand: nil,
                updates: [:], localUpdateBlocked: false
            )
            #expect(health.summary == expected)
            #expect(health.hosts == [
                .init(id: "a", name: "Studio", status: "Setting up…", action: nil),
            ])
        }

        @Test(arguments: [
            (.connected, nil),
            (.notConnected, "T3 Code not connected"),
            (.reconnect, "Reconnect T3 Code"),
            (.offline, "T3 Code offline"),
            (nil, nil),
        ] as [(ServerT3?, String?)], [nil, "meatbox setup t3"])
        func server(row: (status: ServerT3?, text: String?), command: String?) {
            let health = T3Health(
                names: ["local": "This Mac"], outcomes: ["local": .failed],
                publishers: [:], cleanup: [], rule: .all(excluding: []),
                serverHost: "meatbox.example.com", serverStatus: row.status,
                serverCommand: command, updates: [:], localUpdateBlocked: false
            )
            let connected = row.status == .connected ? "Connected · " : ""
            #expect(health.summary == connected + "1 host · All projects")
            let action = row.status == .offline ? nil : command.map(T3Health.Action.copyCommand)
            let server = row.text.map {
                T3Health.Host(id: "meatbox.example.com", name: "meatbox.example.com",
                              status: $0, action: action)
            }
            #expect(health.hosts.first == server ?? health.hosts.last)
            #expect(health.hosts.last?.id == "local")
        }

        struct RowPart<State: Sendable>: Sendable {
            let state: State?
            var text: String?
            var action: T3Health.Action?
        }

        @Test(arguments: [
            .init(state: nil),
            .init(state: .configured),
            .init(state: .offline, text: "Offline"),
            .init(state: .restricted, text: "Needs Full access in T3 Code", action: .openT3Code),
            .init(state: .awaitingAuthorization, text: "Link expired in T3 Code",
                  action: .openT3Code),
            .init(state: .needsHTTPS, text: "Needs an HTTPS server address"),
            .init(state: .conflict, text: "Existing “meatbox” entry in T3 Code"),
            .init(state: .failed, text: "Setup failed"),
        ] as [RowPart<InstallationOutcome>], [
            .init(state: nil),
            .init(state: .enrolled),
            .init(state: .running, text: "Setting up…"),
            .init(state: .incomplete(command: "manual"), text: "Publisher setup incomplete",
                  action: .copyCommand("manual")),
        ] as [RowPart<PublisherStatus>])
        func hostRows(
            registration: RowPart<InstallationOutcome>, publisher: RowPart<PublisherStatus>
        ) {
            for cleanup in [[], ["a"]] {
                let health = T3Health(
                    names: ["a": " "], outcomes: registration.state.map { ["a": $0] } ?? [:],
                    publishers: publisher.state.map { ["a": $0] } ?? [:], cleanup: cleanup,
                    rule: .all(excluding: []), serverHost: "server", serverStatus: .connected,
                    serverCommand: nil, updates: [:], localUpdateBlocked: false
                )
                let parts = [registration.text, publisher.text,
                             cleanup.isEmpty ? nil : "Cleanup pending"].compactMap(\.self)
                #expect(health.hosts == (parts.isEmpty ? [] : [
                    .init(id: "a", name: "a", status: parts.joined(separator: " · "),
                          action: registration.action ?? publisher.action),
                ]))
            }
        }

        @Test(arguments: [
            (.expiredLink, .awaitingAuthorization),
            (.restrictedLink, .restricted),
            (.remoteLoopback, .needsHTTPS),
            (.unreachable, .offline),
            (.foreignEntry, .conflict),
            (.denied, .failed),
        ] as [(T3Error, InstallationOutcome)])
        func registrationFailureOutcomes(failure: T3Error, expected: InstallationOutcome) throws {
            #expect(try InstallationOutcome(failure: failure) == expected)
            #expect(throws: T3Error.reconnect) {
                try InstallationOutcome(failure: T3Error.reconnect)
            }
        }

        @Test func updateRowsKeepTheHostCount() {
            func failure(_ error: T3Error) -> HostUpdateFailure {
                HostUpdateFailure(error, after: nil, now: .now)
            }
            let health = T3Health(
                names: ["local": "This Mac", "a": "Studio", "b": "Laptop"],
                outcomes: ["a": .failed], publishers: [:], cleanup: [],
                rule: .all(excluding: []), serverHost: "server", serverStatus: .connected,
                serverCommand: nil,
                updates: ["a": failure(.denied), "b": failure(.programInUse),
                          "c": failure(.denied)],
                localUpdateBlocked: true
            )
            #expect(health.summary == "Connected · 3 hosts · All projects")
            let blocked = "Update blocked by another Meatbox server"
            #expect(health.hosts == [
                .init(id: "This Mac", name: "This Mac", status: blocked, action: nil),
                .init(id: "a", name: "Studio", status: "Setup failed · Update failed",
                      action: nil),
                .init(id: "b", name: "Laptop", status: blocked, action: nil),
                .init(id: "c", name: "c", status: "Update failed", action: nil),
            ])
        }
    }
#endif
