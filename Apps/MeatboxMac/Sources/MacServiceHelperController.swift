import Darwin
import Foundation
import MeatboxCore
import Observation
import Security
import ServiceManagement

@MainActor @Observable
final class MacServiceHelperController {
    enum ForegroundReason: Equatable {
        case unsignedBuild, requiresApproval, registrationRefused
    }

    enum State: Equatable {
        case stopped, externalServer, starting, background
        case foreground(ForegroundReason)
        case failed(String)
    }

    private enum TeardownResult {
        case stopped, timedOut, superseded
    }

    static let binary = Bundle.main.bundleURL.appending(path: "Contents/Helpers/meatbox")
    static let serviceBinary = Bundle.main.bundleURL.appending(
        path: "Contents/Helpers/MeatboxHelper.app/Contents/MacOS/meatbox"
    )
    private static let teardownTimeout = Duration.seconds(10)
    private static let teardownFailedMessage = "The background service didn’t stop."
    private static let bindFile = URL.homeDirectory.appending(path: ".meatbox/managed-bind")
    private static let networkBind = "0.0.0.0:7420"
    private let preview: Bool
    private let agentPlist: String?
    @ObservationIgnored private var input: Pipe?
    private var process: Process?
    private(set) var state = State.stopped
    private var generation = 0
    var network: Bool

    var agentStatus: SMAppService.Status? {
        agent?.status
    }

    private var serviceTarget: String? {
        guard agentPlist != nil, let id = Bundle.main.bundleIdentifier else { return nil }
        return "gui/\(getuid())/\(id).service"
    }

    static var currentBuild: String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        else { return nil }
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

    var failed: Bool {
        switch state {
        case .failed: true
        default: false
        }
    }

    var description: String {
        switch state {
        case .stopped: "Stopped"
        case .externalServer: "Another service is using port 7420."
        case .starting: "Starting…"
        case .background: "Running in the background"
        case .foreground(.unsignedBuild):
            "Running until Meatbox quits. Unsigned build."
        case .foreground(.requiresApproval):
            "Running until Meatbox quits. Allow Meatbox in Login Items for background access."
        case .foreground(.registrationRefused):
            "Running until Meatbox quits."
        case let .failed(message): message
        }
    }

    func markExternal() {
        if process == nil, !failed {
            state = .externalServer
        }
    }

    func inspectAgent() async -> MacServiceHelperRegistration.AgentPrintInfo? {
        guard let target = serviceTarget else { return nil }
        return await Self.inspectAgent(target: target)
    }

    func isAgentRunning(_ info: MacServiceHelperRegistration.AgentPrintInfo?) -> Bool {
        guard let info, info.isRunning else { return false }
        return info.pid.map(Self.isProcessAlive) != false
    }

    func isAgentRunning() async -> Bool {
        await isAgentRunning(inspectAgent())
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
            if let agentPlist, let agent, let target = serviceTarget {
                try await replaceAgent(agent, plist: agentPlist, target: target,
                                       generation: current)
            } else {
                try foreground(.unsignedBuild)
            }
        } catch {
            guard current == generation else { return }
            state = .failed(error.localizedDescription)
        }
    }

    func reconcile() async {
        guard let agentPlist, let agent, let target = serviceTarget, state != .starting
        else { return }
        if state == .background, agent.status == .requiresApproval {
            state = .stopped
            await start()
            return
        }
        guard agent.status == .enabled, state == .foreground(.requiresApproval), process != nil
        else { return }
        generation += 1
        let current = generation
        state = .starting
        await endForeground()
        guard current == generation else { return }
        do {
            try EnrollmentKeychain.migrateAll()
            try await replaceAgent(agent, plist: agentPlist, target: target, generation: current)
        } catch {
            guard current == generation else { return }
            state = .failed(error.localizedDescription)
        }
    }

    func quit() {
        try? input?.fileHandleForWriting.close()
        input = nil
    }
}

extension MacServiceHelperController {
    private func replaceAgent(
        _ agent: SMAppService, plist: String, target: String, generation current: Int
    ) async throws {
        let teardown = await tearDownAgent(
            plist: plist, target: target, status: agent.status,
            includeRequiresApproval: false, generation: current
        )
        if teardown == .timedOut {
            state = .failed(Self.teardownFailedMessage)
        }
        guard teardown == .stopped else { return }
        try await launch(agent, target: target, generation: current)
        guard current == generation else { return }
        if state == .background {
            UserDefaults.standard.set(Self.currentBuild, forKey: "localServiceBuild")
        }
    }

    private func tearDownAgent(
        plist: String, target: String, status: SMAppService.Status,
        includeRequiresApproval: Bool, generation current: Int
    ) async -> TeardownResult {
        var info = await Self.inspectAgent(target: target)
        guard current == generation, !Task.isCancelled else { return .superseded }
        var observedPids = Set(info?.pid.map { [$0] } ?? [])
        if status == .enabled || (includeRequiresApproval && status == .requiresApproval) {
            try? await Self.unregisterAgent(plist)
            guard current == generation, !Task.isCancelled else { return .superseded }
            info = await Self.inspectAgent(target: target)
            guard current == generation, !Task.isCancelled else { return .superseded }
            info?.pid.map { observedPids.insert($0) }
        }
        if info == nil, !observedPids.contains(where: Self.isProcessAlive) {
            return .stopped
        }
        let clock = ContinuousClock()
        let deadline = clock.now + Self.teardownTimeout
        if info != nil {
            await Self.bootoutAgent(target: target)
            guard current == generation, !Task.isCancelled else { return .superseded }
        }
        return await waitForTeardown(target: target, observedPids: observedPids,
                                     clock: clock, deadline: deadline, generation: current)
    }

    private func waitForTeardown(
        target: String, observedPids initialPids: Set<Int32>,
        clock: ContinuousClock, deadline: ContinuousClock.Instant, generation current: Int
    ) async -> TeardownResult {
        var observedPids = initialPids
        while true {
            let info = await Self.inspectAgent(target: target)
            guard current == generation, !Task.isCancelled else { return .superseded }
            info?.pid.map { observedPids.insert($0) }
            if info == nil, !observedPids.contains(where: Self.isProcessAlive) {
                return .stopped
            }
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { return .timedOut }
            do { try await Task.sleep(for: min(.milliseconds(100), remaining)) } catch {
                return .superseded
            }
            guard current == generation else { return .superseded }
        }
    }

    private func launch(
        _ agent: SMAppService, target: String, generation current: Int
    ) async throws {
        if agent.status == .requiresApproval {
            try foreground(.requiresApproval)
            return
        }
        do {
            try agent.register()
        } catch {
            if agent.status == .requiresApproval {
                try foreground(.requiresApproval)
                return
            }
            let loaded = await Self.inspectAgent(target: target) != nil
            guard current == generation else { return }
            guard !loaded else { throw error }
            try foreground(.registrationRefused)
            return
        }
        switch agent.status {
        case .enabled: state = .background
        case .requiresApproval: try foreground(.requiresApproval)
        case .notRegistered, .notFound: throw CocoaError(.executableNotLoadable)
        @unknown default: throw CocoaError(.executableNotLoadable)
        }
    }

    private func endForeground() async {
        guard let child = process else { return }
        quit()
        await Task.detached { child.waitUntilExit() }.value
        if process === child {
            process = nil
        }
    }

    private func foreground(_ reason: ForegroundReason) throws {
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
        state = .foreground(reason)
    }

    private func shutDown() async {
        generation += 1
        let current = generation
        await endForeground()
        guard current == generation else { return }
        if let agentPlist, let agent, let target = serviceTarget {
            let teardown = await tearDownAgent(
                plist: agentPlist, target: target, status: agent.status,
                includeRequiresApproval: true, generation: current
            )
            if teardown == .timedOut {
                state = .failed(Self.teardownFailedMessage)
            }
            guard teardown == .stopped else { return }
        }
        state = .stopped
    }

    private nonisolated static func unregisterAgent(_ plist: String) async throws {
        try await SMAppService.agent(plistName: plist).unregister()
    }

    private nonisolated static func isProcessAlive(_ pid: Int32) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    private nonisolated static func inspectAgent(
        target: String
    ) async -> MacServiceHelperRegistration.AgentPrintInfo? {
        await Task.detached {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = ["print", target]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return nil }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let text = String(data: data, encoding: .utf8) else { return nil }
            return MacServiceHelperRegistration.parseLaunchctlPrint(text)
        }.value
    }

    private nonisolated static func bootoutAgent(target: String) async {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = ["bootout", target]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return }
            process.waitUntilExit()
        }.value
    }

    func isOwnedServiceRunning() async -> Bool {
        if let process {
            return process.isRunning
        }
        guard state == .background else { return false }
        return await isAgentRunning()
    }

    func perform(_ action: MacServiceHelperRegistration.LaunchAction) async {
        switch action {
        case .none: break
        case .start, .reregister: await start()
        case .unregister: await shutDown()
        }
    }

    func stop() async {
        UserDefaults.standard.set(true, forKey: "localServiceStopped")
        await shutDown()
    }
}
