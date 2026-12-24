#if os(macOS)
    import Foundation

    public enum ServerT3: String, Decodable, Sendable, Equatable {
        case connected
        case notConnected = "t3_not_connected"
        case reconnect = "t3_reconnect"
        case offline = "t3_offline"
    }

    extension HTTPInboxTransport {
        public func serverT3() async throws -> ServerT3 {
            struct Reply: Decodable { let status: ServerT3 }
            let (data, _) = try await send(request("v1/t3/grant"))
            return try JSONDecoder().decode(Reply.self, from: data).status
        }

        func publisherGrant(environment: String, scope: PublisherScope) async throws -> String {
            try await t3("pair/grants", method: "POST", body: .object([
                "environmentId": .string(environment),
                "allowAllProjects": .bool(scope.allowAllProjects),
                "approvedProjectIds": .array(scope.projectIds.sorted().map(JSONValue.string)),
            ])).required("grant")
        }

        func t3(
            _ path: String,
            method: String = "GET",
            body: JSONValue? = nil
        ) async throws -> JSONValue {
            let data = try body.map { try JSONEncoder().encode($0) }
            let call = try await request("v1/" + path, method: method, body: data)
            let (result, _) = try await send(call, accepting: [200, 201, 204])
            return try result.isEmpty ? .null : JSONDecoder().decode(JSONValue.self, from: result)
        }
    }

    extension JSONValue {
        func required(_ key: String) throws -> String {
            guard
                let result = self[key]?.string,
                !result.isEmpty else { throw T3Error.invalidResponse }
            return result
        }

        func items(_ key: String) throws -> [JSONValue] {
            guard case let .array(values) = self[key] else { throw T3Error.invalidResponse }
            return values
        }
    }
#endif
