#if os(macOS)
    import ServiceManagement

    public enum MacServiceHelperRegistration {
        public struct AgentPrintInfo: Equatable, Sendable {
            public let state: String?
            public let pid: Int32?
            public let parentBundleVersion: String?

            public init(
                state: String? = nil,
                pid: Int32? = nil,
                parentBundleVersion: String? = nil
            ) {
                self.state = state
                self.pid = pid
                self.parentBundleVersion = parentBundleVersion
            }

            public var isRunning: Bool {
                state == "running"
            }
        }

        public enum LaunchAction: Equatable, Sendable {
            case none
            case start
            case reregister
            case unregister
        }

        private static let flatBlocks: Set<String> = [
            "environment",
            "inherited environment",
            "default environment",
            "arguments",
        ]

        public static func parseLaunchctlPrint(_ output: String) -> AgentPrintInfo {
            var depth = 0
            var flatBlockClose: String?
            var state: String?
            var pid: Int32?
            var parentBundleVersion: String?
            for rawLine in output.split(whereSeparator: \.isNewline) {
                if let close = flatBlockClose {
                    if rawLine == close {
                        flatBlockClose = nil
                        depth = max(0, depth - 1)
                    }
                    continue
                }
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line == "}" {
                    depth = max(0, depth - 1)
                } else if opensBlock(line) {
                    if depth == 1 {
                        flatBlockClose = flatBlockCloseMarker(line, rawLine: rawLine)
                    }
                    depth += 1
                } else if depth == 1 {
                    recordTopLevelField(
                        line,
                        state: &state,
                        pid: &pid,
                        parentBundleVersion: &parentBundleVersion
                    )
                }
            }
            return AgentPrintInfo(
                state: state,
                pid: pid,
                parentBundleVersion: parentBundleVersion
            )
        }

        private static func opensBlock(_ line: String) -> Bool {
            line == "{" || line.hasSuffix(" = {") || line.hasSuffix(" => {")
        }

        private static func flatBlockCloseMarker(_ line: String, rawLine: Substring) -> String? {
            guard line.hasSuffix(" = {") else { return nil }
            let key = line.dropLast(4).trimmingCharacters(in: .whitespaces)
            guard flatBlocks.contains(key) else { return nil }
            return rawLine.prefix { $0 == "\t" || $0 == " " } + "}"
        }

        private static func recordTopLevelField(
            _ line: String,
            state: inout String?,
            pid: inout Int32?,
            parentBundleVersion: inout String?
        ) {
            guard let (key, value) = topLevelPair(line) else { return }
            switch key {
            case "state": state = value
            case "pid": pid = Int32(value).flatMap { $0 > 0 ? $0 : nil } ?? pid
            case "parent bundle version": parentBundleVersion = value
            default: break
            }
        }

        private static func topLevelPair(_ line: String) -> (String, String)? {
            guard let separator = line.range(of: " = ") else { return nil }
            let key = line[..<separator.lowerBound].trimmingCharacters(in: .whitespaces)
            let value = line[separator.upperBound...].trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : (key, value)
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

        private static func nonEmpty(_ value: String?) -> String? {
            guard let value, !value.isEmpty else { return nil }
            return value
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
            currentBuild: String?,
            agentBuild: String? = nil
        ) -> LaunchAction {
            guard !stoppedByUser else { return .none }
            let externalServer = portOccupied && !agentRunning
            guard !externalServer else { return .none }
            if agentRunning {
                if needsLocalSetup {
                    return .unregister
                }
                if status != .enabled {
                    return .reregister
                }
            }
            if status == .enabled {
                if needsLocalSetup {
                    return .unregister
                }
                let storedBuild = nonEmpty(registeredBuild)
                let liveBuild = agentRunning ? nonEmpty(agentBuild) : nil
                if let expectedBuild = nonEmpty(currentBuild) {
                    if (storedBuild ?? liveBuild) != expectedBuild {
                        return .reregister
                    }
                    if storedBuild == nil {
                        return .none
                    }
                }
                return !portOccupied && managesFirstAccount ? .start : .none
            }
            return managesFirstAccount ? .start : .none
        }
    }
#endif
