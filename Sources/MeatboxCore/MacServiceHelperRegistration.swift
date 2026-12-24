#if os(macOS)
    import ServiceManagement

    public enum MacServiceHelperRegistration {
        public enum LaunchAction: Equatable, Sendable {
            case none
            case start
            case reregister
            case unregister
        }

        public static func shouldRegister(_ status: SMAppService.Status) -> Bool {
            switch status {
            case .notRegistered, .notFound:
                true
            case .enabled, .requiresApproval:
                false
            @unknown default:
                false
            }
        }

        // swiftlint:disable:next function_parameter_count
        public static func launchAction(
            status: SMAppService.Status?,
            agentRunning: Bool,
            stoppedByUser: Bool,
            portOccupied: Bool,
            managesFirstAccount: Bool,
            needsLocalSetup: Bool,
            registeredBuild: String?,
            currentBuild: String?
        ) -> LaunchAction {
            guard !stoppedByUser else { return .none }
            let externalServer = portOccupied && !agentRunning
            guard !externalServer else { return .none }
            if status == .enabled {
                if needsLocalSetup {
                    return .unregister
                }
                if let currentBuild, !currentBuild.isEmpty, registeredBuild != currentBuild {
                    return .reregister
                }
                return !portOccupied && managesFirstAccount ? .start : .none
            }
            return managesFirstAccount ? .start : .none
        }
    }
#endif
