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
                publishers: ["local": .enrolled, "a": .running], commands: [:],
                cleanup: [], rule: rule, serverHost: "server", serverStatus: .connected,
                serverCommand: nil, updates: [:], localUpdateBlocked: false
            )
            #expect(health.summary == expected)
            #expect(health.attention.isEmpty)
        }

        @Test(arguments: [
            (.connected, nil),
            (.notConnected, "T3 Code not connected"),
            (.reconnect, "Reconnect T3 Code"),
            (.offline, "T3 Code offline"),
            (nil, nil),
        ] as [(ServerT3?, String?)], [nil, "meatbox setup t3"])
        func server(row: (status: ServerT3?, problem: String?), command: String?) {
            let health = T3Health(
                names: ["local": "This Mac"], outcomes: ["local": .failed],
                publishers: [:], commands: [:], cleanup: [], rule: .all(excluding: []),
                serverHost: "meatbox.example.com", serverStatus: row.status,
                serverCommand: command, updates: [:], localUpdateBlocked: false
            )
            let connected = row.status == .connected ? "Connected · " : ""
            #expect(health.summary == connected + "1 host · All projects")
            let server = row.problem.map {
                T3Health.Host(id: "meatbox.example.com", name: "meatbox.example.com",
                              problem: $0, command: row.status == .offline ? nil : command)
            }
            #expect(health.attention.first == server ?? health.attention.last)
            #expect(health.attention.last?.id == "local")
        }

        @Test func attentionOnly() {
            let health = T3Health(
                names: ["local": "This Mac", "a": "Studio", "b": "", "c": "Laptop", "e": "Mini"],
                outcomes: [
                    "local": .configured, "a": .failed, "b": .configured, "c": .offline,
                    "e": .conflict,
                ],
                publishers: ["local": .enrolled, "a": .incomplete, "b": .unavailable(.restricted)],
                commands: ["a": "manual"], cleanup: ["d"], rule: .all(excluding: []),
                serverHost: "server", serverStatus: .connected, serverCommand: nil,
                updates: [:], localUpdateBlocked: false
            )
            #expect(health.attention == [
                .init(id: "a", name: "Studio",
                      problem: "Registration failed · Publisher setup incomplete",
                      command: "manual"),
                .init(id: "b", name: "b", problem: "Publisher setup restricted", command: nil),
                .init(id: "c", name: "Laptop", problem: "Registration offline", command: nil),
                .init(id: "d", name: "d", problem: "Cleanup pending", command: nil),
                .init(id: "e", name: "Mini",
                      problem: "Registration blocked by an existing “meatbox” entry",
                      command: nil),
            ])
        }

        @Test func updateRowsKeepTheHostCount() {
            func failure(_ error: T3Error) -> HostUpdateFailure {
                HostUpdateFailure(error, after: nil, now: .now)
            }
            let health = T3Health(
                names: ["local": "This Mac", "a": "Studio", "b": "Laptop"],
                outcomes: ["a": .failed], publishers: [:], commands: [:], cleanup: [],
                rule: .all(excluding: []), serverHost: "server", serverStatus: .connected,
                serverCommand: nil,
                updates: ["a": failure(.denied), "b": failure(.programInUse),
                          "c": failure(.denied)],
                localUpdateBlocked: true
            )
            #expect(health.summary == "Connected · 3 hosts · All projects")
            let blocked = "Update blocked by another Meatbox server"
            #expect(health.attention == [
                .init(id: "This Mac", name: "This Mac", problem: blocked, command: nil),
                .init(id: "a", name: "Studio", problem: "Registration failed · Update failed",
                      command: nil),
                .init(id: "b", name: "Laptop", problem: blocked, command: nil),
                .init(id: "c", name: "c", problem: "Update failed", command: nil),
            ])
        }
    }
#endif
