#if os(macOS)
    import CryptoKit
    import Foundation

    public struct T3Grant: Codable, Sendable {
        public let environmentId: String
        public let issuer: String
        public let clientId: String
        public let token: String
        public let expiresAt: Date
        let revocation: URL
        var grantGeneration: UUID? = UUID()

        public func deliveryData(for server: T3Server) throws -> Data {
            guard let grantGeneration, server.environmentId == environmentId,
                  server.issuer == issuer, expiresAt > Date(),
                  let expiry = T3Authorization.seconds(expiresAt) else { throw T3Error.reconnect }
            return try JSONSerialization.data(withJSONObject: [
                "environmentId": environmentId, "endpoint": server.endpoint.absoluteString,
                "token": token, "expiresAt": expiry,
                "grantGeneration": grantGeneration.uuidString,
            ])
        }

        public func revoke() async throws {
            guard revocation.absoluteString.hasPrefix(issuer + "/") else { throw T3Error.mismatch }
            _ = try await T3Authorization.form(revocation, ["client_id": clientId, "token": token])
        }
    }

    public enum T3Authorization {
        static func seconds(_ date: Date) -> Int64? {
            Int64(exactly: date.timeIntervalSince1970.rounded(.down))
        }

        static func expiry(in seconds: Decimal, from now: Date = Date()) -> Date? {
            let date = now.addingTimeInterval(NSDecimalNumber(decimal: seconds).doubleValue)
            return self.seconds(date) == nil ? nil : date
        }

        fileprivate static func form(
            _ url: URL,
            _ values: [String: String]
        ) async throws -> JSONValue {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue(
                "application/x-www-form-urlencoded",
                forHTTPHeaderField: "Content-Type"
            )
            let pairs = values.map { key, value in
                key + "=" +
                    (value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
            }
            request.httpBody = Data(pairs.joined(separator: "&").utf8)
            return try await T3Discovery.fetch(request)
        }

        private static func metadata(_ server: T3Server) async throws -> JSONValue {
            let resource = try await T3Discovery.fetch(URLRequest(url:
                server.address("/.well-known/oauth-protected-resource/mcp")))
            guard
                resource["resource"] == .string(server.endpoint.absoluteString),
                case let .array(issuers) = resource["authorization_servers"],
                issuers.contains(.string(server.issuer)) else { throw T3Error.mismatch }
            let auth = try await T3Discovery.fetch(URLRequest(url:
                server.address("/.well-known/oauth-authorization-server")))
            guard
                auth["issuer"] == .string(server.issuer),
                case let .array(methods) = auth["code_challenge_methods_supported"],
                methods.contains(.string("S256")) else { throw T3Error.mismatch }
            return auth
        }

        private static func register(_ address: URL, redirect: URL) async throws -> String {
            var request = URLRequest(url: address)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "client_name": "Meatbox for Mac", "redirect_uris": [redirect.absoluteString],
                "token_endpoint_auth_method": "none", "grant_types": ["authorization_code"],
                "response_types": ["code"],
            ])
            let response = try await T3Discovery.fetch(request)
            guard let identifier = response["client_id"]?.string
            else { throw T3Error.invalidResponse }
            return identifier
        }

        private static func code(
            _ url: URL,
            redirect: URL,
            state: String,
            issuer: String
        ) throws -> String {
            guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw T3Error.mismatch
            }
            let params = parts.queryItems ?? []
            parts.query = nil
            func field(_ name: String) -> String? {
                let matches = params.filter { $0.name == name }
                return matches.count == 1 ? matches.first?.value : nil
            }
            guard parts.url == redirect, field("state") == state, field("iss") == issuer else {
                throw T3Error.mismatch
            }
            guard let code = field("code"), !code.isEmpty else { throw T3Error.denied }
            return code
        }

        public static func authorize(
            _ server: T3Server, open: @escaping @Sendable (URL) async throws -> Void
        ) async throws -> T3Grant {
            try await T3Callback.listen { redirect, callback in
                try await authorize(server, redirect: redirect) { url in
                    try await open(url)
                    return try await callback()
                }
            }
        }

        private static func authorize(
            _ server: T3Server,
            redirect: URL,
            open: @Sendable (URL) async throws -> URL
        ) async throws -> T3Grant {
            let metadata = try await metadata(server)
            func url(_ field: String) throws -> URL {
                guard
                    let raw = metadata[field]?.string, raw.hasPrefix(server.issuer + "/"),
                    let endpoint = URL(string: raw),
                    T3Server.valid(endpoint) else { throw T3Error.mismatch }
                return endpoint
            }
            let authorize = try url("authorization_endpoint")
            let token = try url("token_endpoint")
            let revocation = try url("revocation_endpoint")
            let client = try await register(url("registration_endpoint"), redirect: redirect)
            let verifier = try Data.randomSecret(count: 32).base64URL
            let state = try Data.randomSecret(count: 32).base64URL
            let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
            let shared = ["client_id": client, "redirect_uri": redirect.absoluteString,
                          "resource": server.endpoint.absoluteString]
            let params = shared.merging([
                "response_type": "code",
                "state": state,
                "code_challenge": challenge,
                "code_challenge_method": "S256",
            ]) { _, new in new }
            let callback = try await open(authorize
                .appending(queryItems: params.map(URLQueryItem.init)))
            let code = try code(callback, redirect: redirect, state: state, issuer: server.issuer)
            let result = try await form(token, shared.merging([
                "grant_type": "authorization_code",
                "code": code,
                "code_verifier": verifier,
            ]) { _, new in new })
            guard
                let access = result["access_token"]?.string, !access.isEmpty,
                result["token_type"]?.string?.lowercased() == "bearer",
                case let .number(seconds) = result["expires_in"], seconds > 0,
                let expiresAt = expiry(in: seconds)
            else {
                throw T3Error.invalidResponse
            }
            return T3Grant(
                environmentId: server.environmentId,
                issuer: server.issuer,
                clientId: client,
                token: access,
                expiresAt: expiresAt,
                revocation: revocation
            )
        }
    }
#endif
