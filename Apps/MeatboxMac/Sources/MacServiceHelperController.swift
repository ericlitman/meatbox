import Darwin
import Foundation
import MeatboxCore
import Observation
import Security
import ServiceManagement

@MainActor @Observable
final class MacServiceHelperController {
    enum State: Equatable {
        case stopped, externalServer, starting, background
        case foreground(reason: String)
        case failed(String)
    }

    static let binary = Bundle.main.bundleURL.appending(path: "Contents/Helpers/meatbox")
    static let serviceBinary = Bundle.main.bundleURL.appending(
        path: "Contents/Helpers/MeatboxHelper.app/Contents/MacOS/meatbox"
    )
    private let preview: Bool
    private let agentPlist: String?
    @ObservationIgnored private var input: Pipe?
    private var process: Process?
    private(set) var state = State.stopped
    private var generation = 0
    private static let bindFile = URL.homeDirectory.appending(path: ".meatbox/managed-bind")
    private static let networkBind = "0.0.0.0:7420"
    var network: Bool

    var agentStatus: SMAppService.Status? {
        agent?.status
    }

    static var currentBuild: String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        else {
            return nil
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    init(preview: Bool) {
        self.preview = preview
        network = !preview && (try? String(contentsOf: Self.bindFile, encoding: .utf8))
            == Self.networkBind
        if !preview, let id = Bundle.main.bundleIdentifier, Self.signed {
            let plist = "\(id).service.plist"
            agentPlist = plist
            if SMAppService.agent(plistName: plist).status == .enabled {
                state = .background
            }
        } else {
            agentPlist = nil
        }
    }

    private var agent: SMAppService? {
        agentPlist.map(SMAppService.agent(plistName:))
    }

    private nonisolated static func unregisterAgent(_ plist: String) async throws {
        try await SMAppService.agent(plistName: plist).unregister()
    }

    private static var signed: Bool {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard let executable = Bundle.main.executableURL,
              SecStaticCodeCreateWithPath(executable as CFURL, [], &code) == errSecSuccess,
              let code,
              SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
              let flags = (info as? [String: Any])?[kSecCodeInfoFlags as String] as? UInt32
        else { return false }
        return flags & SecCodeSignatureFlags.adhoc.rawValue == 0
    }

    var available: Bool {
        !preview && [Self.binary, Self.serviceBinary].allSatisfy {
            FileManager.default.isExecutableFile(atPath: $0.path)
        }
    }

    var running: Bool {
        process != nil || state == .background || state == .starting
    }

    var description: String {
        switch state {
        case .stopped: "Stopped"
        case .externalServer: "Another service is using port 7420."
        case .starting: "Starting…"
        case .background: "Running in the background"
        case let .foreground(reason): "Running until Meatbox quits. \(reason)"
        case let .failed(message): message
        }
    }

    func external() {
        if !running {
            state = .externalServer
        }
    }

    func markExternal() {
        if process == nil {
            state = .externalServer
        }
    }

    func isAgentRunning() async -> Bool {
        guard agentStatus == .enabled, let id = Bundle.main.bundleIdentifier else { return false }
        let service = "\(id).service"
        return await Task.detached {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = ["list", service]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return false }
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let text = String(data: output.fileHandleForReading.readDataToEndOfFile(),
                                    encoding: .utf8),
                  let match = text.range(of: #""PID" = ([0-9]+);"#, options: .regularExpression),
                  let pid = Int32(text[match].filter(\.isNumber)), pid > 0
            else { return false }
            return kill(pid, 0) == 0
        }.value
    }

    static func isLoopbackPort7420Occupied() async -> Bool {
        await Task.detached {
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
            guard descriptor >= 0 else { return false }
            defer { close(descriptor) }
            let flags = fcntl(descriptor, F_GETFL, 0)
            _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)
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

    func start() async {
        guard available, process == nil, state != .starting else { return }
        UserDefaults.standard.set(false, forKey: "localServiceStopped")
        generation += 1
        let current = generation
        state = .starting
        do {
            try EnrollmentKeychain.migrateAll()
            let bind = network ? Self.networkBind : "127.0.0.1:7420"
            try FileManager.default.createDirectory(at: Self.bindFile.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try bind.write(to: Self.bindFile, atomically: true, encoding: .utf8)
            if let agentPlist, let agent {
                if agent.status == .enabled {
                    try await Self.unregisterAgent(agentPlist)
                    guard current == generation else { return }
                }
                try launch(agent)
            } else {
                try foreground("Unsigned build.")
            }
            if state == .background {
                UserDefaults.standard.set(Self.currentBuild, forKey: "localServiceBuild")
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func launch(_ agent: SMAppService) throws {
        if MacServiceHelperRegistration.shouldRegister(agent.status) {
            do { try agent.register() } catch {
                guard agent.status == .requiresApproval else { throw error }
            }
        }
        switch agent.status {
        case .enabled:
            state = .background
        case .requiresApproval:
            try foreground("Allow Meatbox in Login Items for background access.")
        case .notRegistered, .notFound:
            throw CocoaError(.executableNotLoadable)
        @unknown default:
            throw CocoaError(.executableNotLoadable)
        }
    }

    func reconcile() async {
        guard let agentPlist, let agent, state != .starting else { return }
        if state == .background, agent.status == .requiresApproval {
            state = .stopped
            await start()
            return
        }
        let current = generation
        guard agent.status == .enabled, process != nil else { return }
        state = .starting
        await endForeground()
        guard current == generation else { return }
        do {
            try EnrollmentKeychain.migrateAll()
            try await Self.unregisterAgent(agentPlist)
            guard current == generation else { return }
            try agent.register()
            state = .background
            UserDefaults.standard.set(Self.currentBuild, forKey: "localServiceBuild")
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func quit() {
        try? input?.fileHandleForWriting.close()
        input = nil
    }

    private func endForeground() async {
        guard let child = process else { return }
        quit()
        await Task.detached { child.waitUntilExit() }.value
        process = nil
    }

    private func foreground(_ reason: String) throws {
        let child = Process()
        child.executableURL = Self.serviceBinary
        child.arguments = ["serve", "--managed", "--exit-on-stdin-eof"]
        let pipe = Pipe()
        child.standardInput = pipe
        child.terminationHandler = { [weak self] child in
            Task { @MainActor in
                guard let self, self.process === child, self.input != nil else { return }
                self.quit()
                self.process = nil
                self.state = .failed("Service stopped. Check the helper and port 7420.")
            }
        }
        try child.run()
        input = pipe
        process = child
        state = .foreground(reason: reason)
    }
}

extension MacServiceHelperController {
    static var hasServerData: Bool {
        FileManager.default.fileExists(
            atPath: URL.homeDirectory.appending(path: ".meatbox/server/meatbox.sqlite3").path
        )
    }

    var problemMessage: String {
        switch state {
        case .externalServer:
            "Another service is using port 7420."
        case let .failed(message):
            message
        case .stopped, .starting, .background, .foreground:
            available
                ? PairingProblem.unreachable.message
                : "This build doesn’t include the local service."
        }
    }

    func isOwnedServiceRunning() async -> Bool {
        if let process {
            return process.isRunning
        }
        guard state == .background else { return false }
        return await isAgentRunning()
    }

    private static let startupHealthPeriod = Duration.seconds(60)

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
        guard matched else { return false }
        return await isOwnedServiceRunning()
    }

    func perform(_ action: MacServiceHelperRegistration.LaunchAction) async {
        switch action {
        case .none:
            break
        case .start, .reregister:
            await start()
        case .unregister:
            await shutDown()
        }
    }

    func stop() async {
        UserDefaults.standard.set(true, forKey: "localServiceStopped")
        await shutDown()
    }

    private func shutDown() async {
        generation += 1
        do {
            let registered = agent?.status == .enabled || agent?.status == .requiresApproval
            if let agentPlist, registered {
                try await Self.unregisterAgent(agentPlist)
            }
            await endForeground()
            state = .stopped
        } catch { state = .failed(error.localizedDescription) }
    }
}
