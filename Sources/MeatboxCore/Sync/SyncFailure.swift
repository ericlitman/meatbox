import CloudKit
import Foundation

public enum SyncFailure: Equatable, Sendable {
    case noNetwork
    case serverUnreachable(host: String)
    case unauthorized
    case serverUpdateRequired
    case other

    init(_ error: any Error, endpoint: URL?) {
        switch error {
        case URLError.notConnectedToInternet, CKError.networkUnavailable, CKError.networkFailure:
            self = .noNetwork
        case InboxError.rejected(401, _), URLError.userAuthenticationRequired:
            self = .unauthorized
        case InboxError.serverUpdateRequired:
            self = .serverUpdateRequired
        case URLError.cannotConnectToHost, URLError.cannotFindHost, URLError.dnsLookupFailed,
             URLError.timedOut, URLError.networkConnectionLost:
            if let host = endpoint?.serverHost, !host.isEmpty {
                self = .serverUnreachable(host: host)
            } else {
                self = .other
            }
        default:
            self = .other
        }
    }

    public var title: String {
        switch self {
        case .noNetwork: "You’re offline"
        case .serverUnreachable: "Can’t reach your server"
        case .unauthorized: "This device was disconnected"
        case .serverUpdateRequired: "Server update required"
        case .other: "Couldn’t load inbox"
        }
    }

    public var recovery: String {
        switch self {
        case .noNetwork: "Check your connection and try again."
        case let .serverUnreachable(host): "Check that Meatbox is running on \(host)."
        case .unauthorized: "Pair this device again to keep receiving decisions."
        case .serverUpdateRequired:
            "Update your Meatbox server, then try again. " +
                "If it’s already current, check the server address."
        case .other: "Try again in a moment."
        }
    }
}
