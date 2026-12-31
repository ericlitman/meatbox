import Darwin
import Foundation
import MeatboxCore

extension MacServiceHelperController {
    private static let startupHealthPeriod = Duration.seconds(60)

    static var hasServerData: Bool {
        FileManager.default.fileExists(
            atPath: URL.homeDirectory.appending(path: ".meatbox/server/meatbox.sqlite3").path
        )
    }

    var problemMessage: String {
        switch state {
        case .externalServer: "Another service is using port 7420."
        case .teardownTimedOut: description
        case let .failed(message): message
        case .stopped, .starting, .background, .foreground:
            available
                ? PairingProblem.unreachable.message
                : "This build doesn’t include the local service."
        }
    }

    static func isLoopbackPort7420Occupied() async -> Bool {
        await Task.detached {
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
            guard descriptor >= 0 else { return false }
            defer { close(descriptor) }
            _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL, 0) | O_NONBLOCK)
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = UInt16(7420).bigEndian
            address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if result == 0 {
                return true
            }
            guard errno == EINPROGRESS else { return false }
            var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
            guard poll(&pollDescriptor, 1, 100) > 0 else { return false }
            var error = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &length)
            return error == 0
        }.value
    }

    func waitUntilReady() async throws -> MeatboxRuntime.LocalHealth? {
        let clock = ContinuousClock()
        let deadline = clock.now + Self.startupHealthPeriod
        while running {
            try Task.checkCancellation()
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { return nil }
            let seconds = Double(remaining.components.seconds)
                + Double(remaining.components.attoseconds) / 1e18
            if await isOwnedServiceRunning() {
                if let status = try? await MeatboxRuntime.fetchHealth(timeout: min(seconds, 2)) {
                    return await isOwnedServiceRunning() ? status : nil
                }
            }
            guard running else { return nil }
            let left = clock.now.duration(to: deadline)
            guard left > .zero else { return nil }
            try await Task.sleep(for: min(.milliseconds(150), left))
        }
        return nil
    }

    func serves(_ account: ServerAccount) async -> Bool {
        guard Self.hasServerData, await isOwnedServiceRunning(),
              let loopback = URL(string: MeatboxRuntime.defaultEndpoint),
              let client = try? HTTPInboxTransport(endpoint: loopback)
        else { return false }
        let matched = await (try? client.serves(account)) == true
        await client.stop()
        return matched ? await isOwnedServiceRunning() : false
    }
}
