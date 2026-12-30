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
            var retainedLocalData = false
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
            .init(status: .notRegistered, agentRunning: false, stopped: false, occupied: false,
                  manages: false, registered: nil, current: "1", retainedLocalData: true,
                  expected: .start),
            .init(status: .enabled, agentRunning: false, stopped: false, occupied: false,
                  manages: false, registered: "1", current: "1", retainedLocalData: true,
                  expected: .start),
            .init(status: .notRegistered, agentRunning: false, stopped: true, occupied: false,
                  manages: false, registered: nil, current: "1", retainedLocalData: true,
                  expected: .none),
            .init(status: .notRegistered, agentRunning: false, stopped: false, occupied: true,
                  manages: false, registered: nil, current: "1", retainedLocalData: true,
                  expected: .none),
        ]

        @Test(arguments: launchCases)
        func launchDecision(_ item: LaunchCase) {
            #expect(MacServiceHelperRegistration.launchAction(
                status: item.status, agentRunning: item.agentRunning,
                stoppedByUser: item.stopped, portOccupied: item.occupied,
                managesFirstAccount: item.manages, needsLocalSetup: item.needsLocalSetup,
                retainedLocalData: item.retainedLocalData,
                registeredBuild: item.registered, currentBuild: item.current
            ) == item.expected)
        }
    }
#endif
