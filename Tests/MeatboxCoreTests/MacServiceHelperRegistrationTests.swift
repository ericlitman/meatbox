#if os(macOS)
    import MeatboxCore
    import ServiceManagement
    import Testing

    struct MacServiceHelperRegistrationTests {
        struct StatusCase: Sendable {
            let status: SMAppService.Status
            let expected: Bool
        }

        static let statusCases: [StatusCase] = [
            StatusCase(status: .notRegistered, expected: true),
            StatusCase(status: .notFound, expected: true),
            StatusCase(status: .enabled, expected: false),
            StatusCase(status: .requiresApproval, expected: false),
        ]

        @Test(arguments: statusCases)
        func registrationDecision(_ item: StatusCase) {
            #expect(MacServiceHelperRegistration.shouldRegister(item.status) == item.expected)
        }

        struct LaunchCase: Sendable {
            let status: SMAppService.Status?
            let agentRunning: Bool
            let stopped: Bool
            let occupied: Bool
            let manages: Bool
            let registered: String?
            let current: String?
            var needsLocalSetup = false
            var agentBuild: String?
            let expected: MacServiceHelperRegistration.LaunchAction
        }

        static let launchCases: [LaunchCase] = [
            .init(status: .enabled, agentRunning: true, stopped: false, occupied: false,
                  manages: true, registered: "1", current: "1", expected: .start),
            .init(status: .enabled, agentRunning: true, stopped: false, occupied: true,
                  manages: false, registered: "1", current: "1", expected: .none),
            .init(status: .enabled, agentRunning: true, stopped: false, occupied: false,
                  manages: true, registered: "1", current: "2", expected: .reregister),
            .init(status: .enabled, agentRunning: true, stopped: false, occupied: false,
                  manages: false, registered: "1", current: "2", expected: .reregister),
            .init(status: .enabled, agentRunning: true, stopped: false, occupied: false,
                  manages: false, registered: nil, current: "2", expected: .reregister),
            .init(status: .notRegistered, agentRunning: false, stopped: true, occupied: false,
                  manages: true, registered: nil, current: "1", expected: .none),
            .init(status: .enabled, agentRunning: true, stopped: true, occupied: false,
                  manages: true, registered: nil, current: "1", expected: .none),
            .init(status: .notRegistered, agentRunning: false, stopped: false, occupied: true,
                  manages: true, registered: nil, current: "1", expected: .none),
            .init(status: .enabled, agentRunning: false, stopped: false, occupied: true,
                  manages: true, registered: "1", current: "2", expected: .none),
            .init(status: .requiresApproval, agentRunning: false, stopped: false, occupied: true,
                  manages: true, registered: nil, current: "1", expected: .none),
            .init(status: nil, agentRunning: false, stopped: false, occupied: true,
                  manages: true, registered: nil, current: "1", expected: .none),
            .init(status: .notRegistered, agentRunning: false, stopped: false, occupied: false,
                  manages: true, registered: nil, current: "1", expected: .start),
            .init(status: .notRegistered, agentRunning: false, stopped: false, occupied: false,
                  manages: false, registered: nil, current: "1", expected: .none),
            .init(status: .enabled, agentRunning: true, stopped: false, occupied: true,
                  manages: false, registered: nil, current: "2", needsLocalSetup: true,
                  expected: .unregister),
            .init(status: .notRegistered, agentRunning: true, stopped: false, occupied: true,
                  manages: false, registered: nil, current: "2", expected: .reregister),
            .init(status: .notRegistered, agentRunning: true, stopped: false, occupied: true,
                  manages: false, registered: nil, current: "2", needsLocalSetup: true,
                  expected: .unregister),
            .init(status: .notRegistered, agentRunning: true, stopped: true, occupied: true,
                  manages: false, registered: nil, current: "2", expected: .none),
            .init(status: .enabled, agentRunning: true, stopped: false, occupied: true,
                  manages: false, registered: nil, current: "2", agentBuild: "2",
                  expected: .none),
            .init(status: .enabled, agentRunning: true, stopped: false, occupied: false,
                  manages: true, registered: nil, current: "2", agentBuild: "2",
                  expected: .none),
            .init(status: .enabled, agentRunning: true, stopped: false, occupied: true,
                  manages: false, registered: nil, current: "2", agentBuild: "1",
                  expected: .reregister),
            .init(status: .enabled, agentRunning: true, stopped: false, occupied: true,
                  manages: false, registered: "1", current: "2", agentBuild: "2",
                  expected: .reregister),
            .init(status: .enabled, agentRunning: true, stopped: false, occupied: true,
                  manages: false, registered: "2", current: "2", agentBuild: "1",
                  expected: .none),
        ]

        @Test(arguments: launchCases)
        func launchDecision(_ item: LaunchCase) {
            #expect(MacServiceHelperRegistration.launchAction(
                status: item.status, agentRunning: item.agentRunning,
                stoppedByUser: item.stopped, portOccupied: item.occupied,
                managesFirstAccount: item.manages, needsLocalSetup: item.needsLocalSetup,
                registeredBuild: item.registered, currentBuild: item.current,
                agentBuild: item.agentBuild
            ) == item.expected)
        }

        struct PrintCase: Sendable {
            let output: String
            let expected: MacServiceHelperRegistration.AgentPrintInfo
        }

        static let printCases: [PrintCase] = [
            PrintCase(
                output: """
                gui/501/com.example.app.service = {
                \tactive count = 1
                \tstate = running
                \tpid = 4321
                \tparent bundle version = 42
                }
                """,
                expected: .init(state: "running", pid: 4321, parentBundleVersion: "42")
            ),
            PrintCase(
                output: """
                gui/501/com.example.app.service = {
                \tactive count = 0
                \tstate = not running
                }
                """,
                expected: .init(state: "not running", pid: nil, parentBundleVersion: nil)
            ),
            PrintCase(
                output: """
                gui/501/com.example.app.service = {
                \tstate = running
                }
                """,
                expected: .init(state: "running", pid: nil, parentBundleVersion: nil)
            ),
            PrintCase(
                output: """
                gui/501/com.example.app.service = {
                \tstate = running
                \tpid = 9102
                \tparent bundle version = 2026.12.30.1
                }
                """,
                expected: .init(state: "running", pid: 9102, parentBundleVersion: "2026.12.30.1")
            ),
            PrintCase(
                output: """
                gui/501/com.example.app.service = {
                \tstate = running
                \tenvironment = {
                \t\tFOO => value = {
                \t\tBAR => {
                \t\tstate = nested
                \t}
                \tLWCR = {
                \t\t"reqs" => {
                \t\t\tstate = nested
                \t\t}
                \t}
                \tpid = 7777
                \tresource coalition = {
                \t\tstate = active
                \t\tpid = 99999
                \t\tparent bundle version = 0
                \t}
                \tparent bundle version = 108
                }
                """,
                expected: .init(state: "running", pid: 7777, parentBundleVersion: "108")
            ),
            PrintCase(
                output: """
                gui/501/com.example.app.service = {
                \tresource coalition = {
                \t\tstate = running
                \t\tpid = 8888
                \t}
                \tstate = not running
                }
                """,
                expected: .init(state: "not running", pid: nil, parentBundleVersion: nil)
            ),
            PrintCase(
                output: "",
                expected: .init(state: nil, pid: nil, parentBundleVersion: nil)
            ),
        ]

        @Test(arguments: printCases)
        func parseLaunchctlPrint(_ item: PrintCase) {
            #expect(MacServiceHelperRegistration.parseLaunchctlPrint(item.output) == item.expected)
        }
    }
#endif
