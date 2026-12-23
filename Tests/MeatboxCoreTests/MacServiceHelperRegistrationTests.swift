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
    }
#endif
