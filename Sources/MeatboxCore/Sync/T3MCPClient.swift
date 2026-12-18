#if os(macOS)
    import Foundation

    public actor T3MCPClient {
        private let session = URLSession(configuration: .ephemeral)
        public nonisolated let server: T3Server
        private let grant: T3Grant
        public nonisolated let generation: UUID?
        private var sessionId: String?
        private var sequence = 0

        public init(server: T3Server, grant: T3Grant) throws {
            guard
                server.environmentId == grant.environmentId, server.issuer == grant.issuer,
                grant.expiresAt > Date() else { throw T3Error.reconnect }
            self.server = server
            self.grant = grant
            generation = grant.grantGeneration
        }

        public func start() async throws {
            let hello = try await send("initialize", [
                "protocolVersion": .string("2025-06-18"), "capabilities": .object([:]),
                "clientInfo": .object([
                    "name": .string("Meatbox for Mac"),
                    "version": .string("1"),
                ]),
            ])
            guard
                hello["protocolVersion"] == .string("2025-06-18"),
                sessionId?.isEmpty == false else { throw T3Error.invalidResponse }
            _ = try await send("notifications/initialized", [:], notify: true)
        }

        public func stop() async {
            if sessionId != nil {
                var request = request()
                request.httpMethod = "DELETE"
                _ = try? await session.data(for: request, delegate: TransferDelegate())
            }
            sessionId = nil
            session.finishTasksAndInvalidate()
        }

        private func request() -> URLRequest {
            var request = URLRequest(url: server.endpoint)
            request.setValue("Bearer " + grant.token, forHTTPHeaderField: "Authorization")
            request.setValue(sessionId, forHTTPHeaderField: "Mcp-Session-Id")
            request.setValue("2025-06-18", forHTTPHeaderField: "MCP-Protocol-Version")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            return request
        }

        private func send(
            _ method: String,
            _ params: [String: JSONValue],
            notify: Bool = false
        ) async throws -> JSONValue {
            guard grant.expiresAt > Date() else { throw T3Error.reconnect }
            sequence += 1
            let identifier = JSONValue.number(Decimal(sequence))
            var body: [String: JSONValue] = [
                "jsonrpc": .string("2.0"), "method": .string(method), "params": .object(params),
            ]
            if !notify {
                body["id"] = identifier
            }
            var request = request()
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
            let (bytes, response) = try await session.bytes(
                for: request,
                delegate: TransferDelegate()
            )
            try T3Discovery.validate(response)
            if method == "initialize" {
                sessionId = (response as? HTTPURLResponse)?
                    .value(forHTTPHeaderField: "Mcp-Session-Id")
            }
            if notify {
                return .null
            }
            let message = try await Self.response(
                bytes,
                sse: response.mimeType == "text/event-stream",
                id: identifier
            )
            guard message["id"] == identifier, let result = message["result"] else {
                throw T3Error.invalidResponse
            }
            return result
        }

        private static func response(
            _ bytes: URLSession.AsyncBytes,
            sse: Bool,
            id: JSONValue
        ) async throws -> JSONValue {
            var data = Data()
            if !sse {
                for try await byte in bytes {
                    data.append(byte)
                }
                return try JSONDecoder().decode(JSONValue.self, from: data)
            }
            var line = Data()
            for try await byte in bytes {
                if byte == 13 {
                    continue
                }
                guard byte == 10 else {
                    line.append(byte)
                    continue
                }
                defer { line.removeAll(keepingCapacity: true) }
                if line.starts(with: "data:".utf8) {
                    data.append(contentsOf: line.dropFirst(5))
                    data.append(10)
                } else if line.isEmpty, !data.isEmpty {
                    let value = try JSONDecoder().decode(JSONValue.self, from: data)
                    if value["id"] == id {
                        return value
                    }
                    data.removeAll()
                }
            }
            throw T3Error.invalidResponse
        }

        public func call(
            _ name: String,
            _ arguments: [String: JSONValue] = [:]
        ) async throws -> JSONValue {
            let result = try await send(
                "tools/call",
                ["name": .string(name), "arguments": .object(arguments)]
            )
            let value: JSONValue
            if let structured = result["structuredContent"] {
                value = structured
            } else {
                let content = try result.items("content")
                guard let text = content.first?["text"]?.string
                else { throw T3Error.invalidResponse }
                value = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
            }
            if result["isError"] == .bool(true) || value["code"] == .string("capability_denied") {
                throw T3Error.denied
            }
            return value
        }
    }
#endif
