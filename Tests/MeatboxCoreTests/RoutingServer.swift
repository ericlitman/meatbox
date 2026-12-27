import CryptoKit
import Foundation
@testable import MeatboxCore
import Network
import Testing

let serverSigningKey = Curve25519.Signing.PrivateKey()

extension NWConnection {
    func receiveRequest(
        pending: Data = Data(),
        advertising: @escaping @Sendable (String) -> String = { $0 },
        interceptIdentity: Bool = true,
        respond: @escaping @Sendable (Data) -> Void
    ) {
        receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
            guard let data else { return }
            let bytes = pending + data
            guard let request = String(data: bytes, encoding: .utf8),
                  let end = request.range(of: "\r\n\r\n")
            else {
                return self.receiveRequest(pending: bytes, advertising: advertising,
                                           interceptIdentity: interceptIdentity, respond: respond)
            }
            let body = Data(request[end.upperBound...].utf8)
            let length = request.lowercased().firstMatch(of: /content-length: (\d+)/)
            if let length, body.count < Int(length.1) ?? 0 {
                return self.receiveRequest(pending: bytes, advertising: advertising,
                                           interceptIdentity: interceptIdentity, respond: respond)
            }
            guard interceptIdentity,
                  let path = request.firstMatch(of: #/^POST (\S*)/v1/identity /#)?.1
            else {
                return respond(bytes)
            }
            guard let fields = try? JSONDecoder().decode([String: String].self, from: body),
                  let challenge = fields["challenge"],
                  let host = request.firstMatch(of: /\r\nHost: ([^\r]*)/)?.1
            else { return self.cancel() }
            let key = serverSigningKey.publicKey.rawRepresentation.base64URL
            let url = advertising("http://\(host)\(path)")
            let message = ["meatbox-identity-v1", "synthetic", key, url, challenge]
                .joined(separator: "\n")
            guard let signature = try? serverSigningKey.signature(for: Data(message.utf8)),
                  let identity = try? JSONEncoder().encode([
                      "accountId": "synthetic", "accountDisplayName": "Synthetic",
                      "publicKeyEd25519": key, "publicUrl": url, "challenge": challenge,
                      "signature": signature.base64URL,
                  ]) else { return self.cancel() }
            let header = "HTTP/1.1 200 OK\r\nContent-Length: \(identity.count)\r\n"
                + "Connection: close\r\n\r\n"
            self.send(content: Data(header.utf8) + identity, completion: .contentProcessed { _ in
                self.cancel()
            })
        }
    }
}

extension NWListener {
    func startOnLoopback() async throws -> URL {
        let boundPort: NWEndpoint.Port = try await withCheckedThrowingContinuation { continuation in
            stateUpdateHandler = { [self] state in
                switch state {
                case .ready:
                    stateUpdateHandler = nil
                    continuation.resume(with: Result { try #require(self.port) })
                case let .failed(error):
                    stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            start(queue: .global())
        }
        return try #require(URL(string: "http://127.0.0.1:\(boundPort.rawValue)"))
    }
}

final class RoutingServer: Sendable {
    private let listener: NWListener

    convenience init(routing route: @escaping @Sendable (String) -> String?) throws {
        try self.init { line, _ in route(line) }
    }

    init(
        advertising: @escaping @Sendable (String) -> String = { $0 },
        respond: @escaping @Sendable (String, Data) -> String?
    ) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receiveRequest(advertising: advertising) { data in
                let line = (String(data: data, encoding: .utf8) ?? "")
                    .prefix { $0 != "\r" && $0 != "\n" }
                guard let end = data.range(of: Data("\r\n\r\n".utf8)),
                      let response = respond(String(line), data[end.upperBound...])
                else {
                    connection.cancel()
                    return
                }
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
    }

    deinit {
        listener.cancel()
    }

    func start() async throws -> URL {
        try await listener.startOnLoopback()
    }

    func transport(root: URL) async throws -> HTTPInboxTransport {
        let account = try AccountDirectory(root: root, accountId: AccountId("synthetic"))
        let credentials = InMemoryCredentialStore()
        credentials.setToken("token", for: account.accountId)
        let key = serverSigningKey.publicKey.rawRepresentation.base64URL
        return try await HTTPInboxTransport(endpoint: start(), account: account,
                                            publicKeyEd25519: key, credentials: credentials)
    }
}
