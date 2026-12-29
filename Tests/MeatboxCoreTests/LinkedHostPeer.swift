#if os(macOS)
    import Foundation
    @testable import MeatboxCore
    import Testing

    struct LinkedHostPeer {
        struct Link: ExpressibleByStringLiteral {
            let id: String
            let status: String
            let access: String?

            init(stringLiteral id: String) {
                self.init(id: id)
            }

            init(id: String, status: String = "reachable", access: String? = "full-access") {
                self.id = id
                self.status = status
                self.access = access
            }
        }

        var launches: [JSONValue] = []
        var entries: [String: JSONValue] = [:]
        var projects: [String: [JSONValue]] = [:]
        var links: [Link] = ["linked", "empty", "probe"]
        var installations: [String] = []
        var failed = false
        var states: [PublisherState] = []
        var grants: [JSONValue] = []
        var decisions = 0
        var organized: [JSONValue] = []
        var archiveFails = false
        var settled: [Bool] = []
        var waits: [Bool] = []
        var outputs: [String: JSONValue] = [:]

        static func provider(_ kind: String) -> JSONValue {
            .object(["driverKind": .string(kind), "providerInstanceId": .string(kind),
                     "models": .array([.object(["id": .string("model")])]),
                     "canRunChildTask": .bool(true), "constraints": .array([])])
        }

        private func entryKey(_ host: String, _ args: JSONValue) -> String {
            if let project = args["projectId"]?.string, !project.isEmpty {
                return host + "/" + project
            }
            return host
        }

        mutating func call(_ name: String, _ args: JSONValue) throws -> JSONValue {
            let host = args["environmentId"]?.string ?? "local"
            switch name {
            case "t3_environment_read":
                return .object(["environmentId": .string(host)])
            case "t3_environment_links":
                return .object(["links": .array(links.map {
                    .object(["environmentId": .string($0.id), "status": .string($0.status),
                             "access": $0.access.map { .string($0) } ?? .null])
                })])
            case "orchestrator_capabilities":
                if host == "probe" {
                    throw T3Error.denied
                }
                let provider = Self.provider(host == "local" ? "muse" : "pi")
                return .object(["runtimeMode": .string("full-access"),
                                "providers": .array([provider])])
            case "t3_project_list":
                return .object(["projects": .array(projects[host] ?? []), "nextCursor": .null])
            case "t3_mcp_servers_read":
                let servers = entries[entryKey(host, args)].map { ["meatbox": $0] } ?? [:]
                return .object(["servers": .object(servers)])
            case "t3_mcp_server_update":
                let key = entryKey(host, args)
                if args["server"] == .null {
                    entries.removeValue(forKey: key)
                } else {
                    entries[key] = args["server"]
                }
                return .object([:])
            default:
                return try thread(name, args, host)
            }
        }

        mutating func thread(
            _ name: String, _ args: JSONValue, _ host: String
        ) throws -> JSONValue {
            switch name {
            case "t3_thread_organize":
                organized.append(args)
                if archiveFails {
                    throw T3Error.denied
                }
                return .object([:])
            case "t3_thread_list":
                let matches = launches.filter { $0["clientRequestId"] == args["titleContains"] }
                return .object(["threads": .array(matches.map {
                    .object(["title": $0["title"] ?? .null, "threadId": .string(host),
                             "latestRunId": $0["clientRequestId"] ?? .null])
                })])
            case "t3_thread_read":
                return .object(["hasMore": .bool(false), "items": .array(launches.map {
                    .object([
                        "text": $0["message"] ?? .null,
                        "runId": $0["clientRequestId"] ?? .null,
                    ])
                })])
            case "t3_thread_launch", "t3_thread_send":
                launches.append(args)
                return try .object(["threadId": .string(host),
                                    "runId": .string(args.required("clientRequestId"))])
            case "t3_thread_wait":
                var result = ["threadId": JSONValue.string(host),
                              "runId": args["runId"] ?? .null, "timedOut": .bool(false)]
                if args["runId"] == nil {
                    #expect(args["untilOutput"] == nil)
                    #expect(args["untilDelegatedWorkSettled"] == .bool(true))
                    #expect(args["timeoutMs"] == .number(30000))
                    guard !settled.isEmpty else { throw T3Error.denied }
                    let done = settled.removeFirst()
                    result["timedOut"] = .bool(!done)
                    result["status"] = .string(done ? "completed" : "running")
                    result["runId"] = .string("later-run")
                } else if failed {
                    result["status"] = .string("failed")
                } else {
                    result["output"] = outputs[host] ?? .object([:])
                }
                return .object(result)
            default:
                Issue.record("Unexpected tool \(name)")
                throw T3Error.invalidResponse
            }
        }

        mutating func response(_ line: String, _ body: Data) throws -> String {
            let value: String
            if line.hasPrefix("GET /v1/session ") {
                value = """
                {"accountId":"synthetic","accountDisplayName":"Example","credentialId":"device",
                "publicKeyEd25519":"\(serverSigningKey.publicKey.rawRepresentation.base64URL)",
                "publicUrl":"https://example.invalid","credentialKind":"owner_device","label":"Mac",
                "allowAllProjects":true,"allowedProjectIds":[],"allowedOperations":["*"],
                "configVersion":1,"serverTime":"2026-01-01T00:00:00Z"}
                """
            } else if line.hasPrefix("GET /v1/pair/requests?publisherEnvironmentId=") {
                waits.append(line.contains("&waitSeconds=30 "))
                guard !states.isEmpty else { throw T3Error.invalidResponse }
                value = #"{"requests":[],"publisher":"\#(states.removeFirst().rawValue)"}"#
            } else if line.hasPrefix("POST /v1/pair/grants ") {
                try grants.append(JSONDecoder().decode(JSONValue.self, from: body))
                value = #"{"grant":"grant.synthetic","expiresAt":"2026-01-01T00:05:00Z"}"#
            } else if line.hasPrefix("POST /v1/pair/requests") {
                decisions += 1
                throw T3Error.denied
            } else if line.hasPrefix("GET /v1/projects ") {
                value = #"{"bindings":[],"projects":[]}"#
            } else if line.hasPrefix("POST /v1/projects") {
                value = #"{"projectId":"project","bindingId":"binding"}"#
            } else if line.hasPrefix("POST /v1/t3/installations ") {
                let payload = try JSONDecoder().decode(JSONValue.self, from: body)
                try installations.append(payload.required("environmentId"))
                value = #"{"installationId":"id","credentialId":"credential","token":"synthetic"}"#
            } else {
                let rpc = try JSONDecoder().decode(JSONValue.self, from: body)
                guard let params = rpc["params"], let args = params["arguments"],
                      let identifier = rpc["id"] else { throw T3Error.invalidResponse }
                let result: JSONValue
                do {
                    let content = try call(params.required("name"), args)
                    result = .object(["structuredContent": content])
                } catch {
                    result = .object(["isError": .bool(true), "structuredContent": .object([:])])
                }
                value = try JSONValue.object(["id": identifier, "result": result]).canonicalJSON()
            }
            return "HTTP/1.1 200 OK\r\nX-Meatbox-Account-Id: synthetic\r\nConnection: close\r\n"
                + "Content-Length: \(value.utf8.count)\r\n\r\n" + value
        }
    }
#endif
