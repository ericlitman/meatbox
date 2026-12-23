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

    func start() async {
        guard available, process == nil, state != .starting else { return }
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
            UserDefaults.standard.set(false, forKey: "localServiceStopped")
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
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func stop() async {
        generation += 1
        UserDefaults.standard.set(true, forKey: "localServiceStopped")
        do {
            let registered = agent?.status == .enabled || agent?.status == .requiresApproval
            if let agentPlist, registered {
                try await Self.unregisterAgent(agentPlist)
            }
            await endForeground()
            state = .stopped
        } catch { state = .failed(error.localizedDescription) }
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
