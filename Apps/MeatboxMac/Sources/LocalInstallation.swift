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
        let binary = MacServiceHelperController.binary
        await helper.start()
        while helper.running {
            if await (try? MeatboxRuntime.fetchHealth()) != nil {
                let found = try await ServerDiscovery.discover(saved: [])
                guard let local = found.first(where: { $0.account.id == id && !$0.pinConflict }),
                      try await enrollment.resume(local.account)
                else { throw PairingProblem.changed }
                try await Task.detached { try installCLI(binary) }.value
                UserDefaults.standard.set(
                    MacServiceHelperController.currentBuild, forKey: "installedCLIBuild"
                )
                return local.account
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw PairingProblem.unreachable
    }

    static func skill(_ command: String, binary: URL) throws {
        let task = Process()
        task.executableURL = binary
        task.arguments = [command]
        task.standardOutput = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    static func refreshCLIIfInstalled(from source: URL, currentBuild: String?) async {
        guard let currentBuild, !currentBuild.isEmpty,
              UserDefaults.standard.string(forKey: "installedCLIBuild") != currentBuild,
              FileManager.default.fileExists(atPath: cliDestination.path) else { return }
        do {
            try await Task.detached { try installCLI(source) }.value
            UserDefaults.standard.set(currentBuild, forKey: "installedCLIBuild")
        } catch {}
    }

    private static func installCLI(_ source: URL) throws {
        let manager = FileManager.default
        let folder = cliDestination.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = cliDestination
        let staged = folder.appending(component: UUID().uuidString)
        try manager.copyItem(at: source, to: staged)
        defer { try? manager.removeItem(at: staged) }
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staged.path)
        let check = Process()
        check.executableURL = staged
        check.arguments = ["local", "initialize", "--help"]
        check.standardOutput = FileHandle.nullDevice
        try check.run()
        check.waitUntilExit()
        guard check.terminationStatus == 0 else { throw CocoaError(.executableNotLoadable) }
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: staged,
                                          options: .usingNewMetadataOnly)
        } else {
            try manager.moveItem(at: staged, to: destination)
        }
        try? skill("install", binary: destination)
        let bin = URL.homeDirectory.appending(path: ".local/bin")
        guard ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":")
            .contains(Substring(bin.path)) == true else { return }
        try manager.createDirectory(at: bin, withIntermediateDirectories: true)
        let link = bin.appending(path: "meatbox")
        do {
            try manager.createSymbolicLink(at: link, withDestinationURL: destination)
        } catch CocoaError.fileWriteFileExists {}
    }
}
