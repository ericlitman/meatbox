import Foundation
@testable import MeatboxCore
import Network
import Testing

final class RoutingServer: Sendable {
    private let listener: NWListener

    init(routing route: @escaping @Sendable (String) -> String?) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                let line = (data.flatMap { String(bytes: $0, encoding: .utf8) } ?? "")
                    .prefix { $0 != "\r" && $0 != "\n" }
                guard let response = route(String(line)) else {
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
        let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(with: Result { try #require(listener.port) })
                case let .failed(error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: .global())
        }
        return try #require(URL(string: "http://127.0.0.1:\(port.rawValue)"))
    }

    func transport(root: URL) async throws -> HTTPInboxTransport {
        let account = try AccountDirectory(root: root, accountId: AccountId("synthetic"))
        let credentials = InMemoryCredentialStore()
        credentials.setToken("token", for: account.accountId)
        let key = Data(repeating: 9, count: 32).base64URL
        return try await HTTPInboxTransport(endpoint: start(), account: account,
                                            publicKeyEd25519: key, credentials: credentials)
    }
}
