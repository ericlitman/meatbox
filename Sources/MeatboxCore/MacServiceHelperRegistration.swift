#if os(macOS)
    import ServiceManagement

    public enum MacServiceHelperRegistration {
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
    }
#endif
