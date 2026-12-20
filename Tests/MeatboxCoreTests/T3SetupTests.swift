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
                cleanup: [], rule: rule
            )
            #expect(health.summary == expected)
            #expect(health.attention.isEmpty)
        }

        @Test func attentionOnly() {
            let health = T3Health(
                names: ["local": "This Mac", "a": "Studio", "b": "", "c": "Laptop", "e": "Mini"],
                outcomes: [
                    "local": .configured, "a": .failed, "b": .configured, "c": .offline,
                    "e": .conflict,
                ],
                publishers: ["local": .enrolled, "a": .incomplete, "b": .unavailable(.restricted)],
                commands: ["a": "manual"], cleanup: ["d"], rule: .all(excluding: [])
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
    }
#endif
