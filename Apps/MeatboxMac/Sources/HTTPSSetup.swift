import MeatboxCore
import SwiftUI

struct HTTPSSetup: View {
    let workspace: MacWorkspace
    @State private var proposal: URL?
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let proposal {
                Text("This Mac must stay awake and signed in.")
                Text("Tailnet only · \(proposal.absoluteString) → 127.0.0.1:7420")
                    .textSelection(.enabled)
                HStack {
                    Spacer()
                    Button("Cancel") { self.proposal = nil }.disabled(busy)
                    Button("Use HTTPS") { run(proposal) }.disabled(busy)
                }
                .buttonStyle(.bordered)
            } else {
                HStack {
                    Spacer()
                    Button("Set up Tailscale HTTPS") { run(nil) }
                        .buttonStyle(.bordered)
                        .disabled(busy)
                }
            }
            if let message {
                Text(message)
            }
        }
    }

    private func run(_ target: URL?) {
        guard !busy, let client = workspace.transport else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                let account = try await client.verifyIdentity()
                guard UserDefaults.standard.string(forKey: "managedAccount") ==
                    account.id.stringValue, client === workspace.transport
                else { throw PairingProblem.changed }
                if let target {
                    _ = try await execute(["https", "--approve", target.absoluteString,
                                           "--account-id", account.id.stringValue,
                                           "--key=\(account.key)", "--current",
                                           account.endpoint.absoluteString])
                    guard client === workspace.transport else { throw PairingProblem.changed }
                    let receipt = "move.\(account.id.stringValue)"
                    UserDefaults.standard.removeObject(forKey: receipt + ".registered")
                    UserDefaults.standard.set(target, forKey: receipt)
                    _ = try await client.migrate(to: target)
                    await workspace.reconcileEndpoint()
                    await workspace.checkLocalHealth()
                    proposal = nil
                } else {
                    proposal = try await execute(["inspect"])
                }
            } catch {
                proposal = nil
                message = (error as? PairingProblem)?.message ?? error.localizedDescription
            }
        }
    }

    private func execute(_ args: [String]) async throws -> URL {
        let binary = MacServiceHelperController.binary
        return try await Task.detached {
            let helper = Process()
            let pipe = Pipe()
            helper.executableURL = binary
            helper.environment = [
                "HOME": URL.homeDirectory.path,
                "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" +
                    ":/Applications/Tailscale.app/Contents/MacOS",
            ]
            helper.arguments = ["setup"] + args
            helper.standardOutput = pipe
            helper.standardError = pipe
            try helper.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            helper.waitUntilExit()
            let result = try JSONDecoder().decode(JSONValue.self, from: data)
            guard helper.terminationStatus == 0, let raw = result["url"]?.string,
                  let url = URL(string: raw), url.scheme == "https"
            else {
                throw NSError(domain: "Meatbox", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: result["message"]?.string ?? "Check Tailscale.",
                ])
            }
            return url
        }.value
    }
}

extension MacWorkspace {
    func reconcileEndpoint() async {
        guard let transport, let saved = current else { return }
        let defaults = UserDefaults.standard
        let receipt = "move.\(saved.id.stringValue)"
        let destination = await transport.endpoint
        guard saved.endpoint != destination || defaults.url(forKey: receipt) == destination
        else { return }
        if defaults.url(forKey: receipt) != destination {
            defaults.set(destination, forKey: receipt)
            defaults.removeObject(forKey: receipt + ".registered")
        }
        do {
            let export = try await enrollment.export(transport)
            guard self.transport === transport, export.account.id == saved.id,
                  export.account.endpoint == destination else { return }
            if current?.endpoint != destination {
                try save([export.account] + accounts.filter { $0.id != saved.id })
                current = export.account
                setup.verified = current
                approval.stop()
                monitorApprovals()
            }
            if !defaults.bool(forKey: receipt + ".registered") {
                await updateT3(.refresh)
            }
            let settled = [.connected, .disconnected].contains(t3Integration.state)
            let idle = !t3Integration.operating && setup.step != .installing && !switching
            if settled, t3Integration.pending.isEmpty, idle {
                defaults.set(true, forKey: receipt + ".registered")
            }
            if !export.synchronized {
                message = "iCloud Keychain unavailable. Use Add Device to pair."
            } else if defaults.bool(forKey: receipt + ".registered") {
                defaults.removeObject(forKey: receipt)
                defaults.removeObject(forKey: receipt + ".registered")
            }
        } catch { report(error) }
    }
}
