import Foundation
import MeatboxCore

enum LocalInstallation {
    static let cliDestination = URL.homeDirectory
        .appending(path: ".local/share/meatbox/bin/meatbox")

    private struct Proposal: Decodable {
        let accountId: AccountId
        let accountDisplayName: String
        let publicKeyEd25519: String
        let publicUrl: URL
        let proposalId: String
        let credentialId: String
        let ownerToken: String
    }

    private struct Status: Decodable {
        let status: String
        let accountId: AccountId?
    }

    @MainActor static func install(
        helper: MacServiceHelperController, enrollment: OwnerEnrollment
    ) async throws -> ServerAccount? {
        guard helper.available else { return nil }
        let binary = MacServiceHelperController.binary
        let input = Pipe()
        let output = Pipe()
        let child = Process()
        child.executableURL = binary
        child.arguments = ["local", "initialize"]
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        defer { try? input.fileHandleForWriting.close() }
        var lines = output.fileHandleForReading.bytes.lines.makeAsyncIterator()
        guard let first = try await lines.next() else { throw PairingProblem.save }
        let data = Data(first.utf8)
        let status = try JSONDecoder().decode(Status.self, from: data)
        if status.status == "external_listener" {
            helper.external()
            return nil
        }
        if status.status == "proposal" {
            let proposal = try JSONDecoder().decode(Proposal.self, from: data)
            let account = ServerAccount(id: proposal.accountId, name: proposal.accountDisplayName,
                                        endpoint: proposal.publicUrl,
                                        key: proposal.publicKeyEd25519)
            try enrollment.stage(account, credentialId: proposal.credentialId,
                                 token: proposal.ownerToken)
            let reply = ["confirmProposalId": proposal.proposalId]
            try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(reply) + [10])
            guard let line = try await lines.next(),
                  let receipt = try? JSONDecoder().decode(Status.self, from: Data(line.utf8)),
                  receipt.status == "committed", receipt.accountId == account.id
            else { throw PairingProblem.save }
        } else if status.status != "already_initialized" {
            return nil
        }
        await Task.detached { child.waitUntilExit() }.value
        guard child.terminationStatus == 0, let id = status.accountId else {
            throw PairingProblem.save
        }
        guard try status.status == "proposal" || enrollment.hasPending(id) else { return nil }
        UserDefaults.standard.set(id.stringValue, forKey: "managedAccount")
        return try await connect(id, helper: helper, enrollment: enrollment)
    }

    @MainActor private static func connect(
        _ id: AccountId, helper: MacServiceHelperController, enrollment: OwnerEnrollment
    ) async throws -> ServerAccount {
        await helper.start()
        guard try await helper.waitUntilReady() != nil else {
            throw PairingProblem.unreachable
        }
        let found = try await ServerDiscovery.discover(saved: [])
        guard let local = found.first(where: { $0.account.id == id && !$0.pinConflict }),
              try await enrollment.resume(local.account)
        else { throw PairingProblem.changed }
        return local.account
    }

    static func skill(_ command: String, binary: URL) async throws {
        try await Task.detached {
            let task = Process()
            task.executableURL = binary
            task.arguments = [command]
            task.standardOutput = FileHandle.nullDevice
            try task.run()
            task.waitUntilExit()
            guard task.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        }.value
    }

    enum UpdateOutcome: String, Decodable {
        case updated, current, newer, unmanaged
    }

    static func updateCLI(from source: URL) throws -> UpdateOutcome {
        struct Update: Decodable {
            let outcome: UpdateOutcome
        }
        let manager = FileManager.default
        try manager.createDirectory(at: cliDestination.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
        let task = Process()
        let output = Pipe()
        task.executableURL = source
        task.arguments = ["setup", "update", "--binary", cliDestination.path]
        task.standardOutput = output
        try task.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw CocoaError(.executableNotLoadable) }
        let outcome = try JSONDecoder().decode(Update.self, from: data).outcome
        if outcome == .updated || outcome == .current {
            let bin = URL.homeDirectory.appending(path: ".local/bin")
            try? manager.createDirectory(at: bin, withIntermediateDirectories: true)
            try? manager.createSymbolicLink(at: bin.appending(path: "meatbox"),
                                            withDestinationURL: cliDestination)
        }
        return outcome
    }
}

extension MacWorkspace {
    @discardableResult func updateLocalCLI() async throws -> LocalInstallation.UpdateOutcome {
        let source = MacServiceHelperController.binary
        let outcome = try await Task.detached {
            try LocalInstallation.updateCLI(from: source)
        }.value
        t3Integration.localUpdateBlocked = outcome == .unmanaged
        if outcome != .unmanaged {
            UserDefaults.standard.set(MacServiceHelperController.currentBuild,
                                      forKey: "installedCLIBuild")
        }
        return outcome
    }

    func installLocalCLI() async throws {
        let outcome = try await updateLocalCLI()
        if outcome == .updated || outcome == .current {
            try? await LocalInstallation.skill(
                "install", binary: LocalInstallation.cliDestination
            )
        }
    }

    func installPendingLocalCLI(for account: ServerAccount) async throws {
        try Task.checkCancellation()
        guard (try? enrollment.hasPending(account.id)) == true,
              await helper.serves(account)
        else { return }
        try await installLocalCLI()
        try Task.checkCancellation()
    }

    func refreshLocalCLI() async {
        guard helper.available,
              let build = MacServiceHelperController.currentBuild, !build.isEmpty,
              UserDefaults.standard.string(forKey: "installedCLIBuild") != build,
              FileManager.default.fileExists(atPath: LocalInstallation.cliDestination.path)
        else { return }
        _ = try? await updateLocalCLI()
    }
}
