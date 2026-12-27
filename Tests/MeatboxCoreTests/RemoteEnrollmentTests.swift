import CryptoKit
import Foundation
@testable import MeatboxCore
import Testing

@Test func claimSignatureBindsServerInstallationAndOwnerKey() throws {
    let server = Curve25519.Signing.PrivateKey()
    let device = Curve25519.Signing.PrivateKey()
    let url = try #require(URL(string: "https://node.example:7443"))
    let key = device.rawRepresentation
    let claim = try RemoteEnrollment.Claim(
        accountId: AccountId("acct_sample"),
        publicKeyEd25519: server.publicKey.rawRepresentation.base64URL,
        publicUrl: url, installationId: "install", proposalId: "nonce",
        claimPublicKey: RemoteEnrollment.publicKey(key), expiresAt: 123_456_789
    )
    let text = [
        "meatbox-bootstrap-v1", "acct_sample", server.publicKey.rawRepresentation.base64URL,
        url.absoluteString, "install", "nonce", device.publicKey.rawRepresentation.base64URL,
        "123456789",
    ].joined(separator: "\n")
    let signature = try server.signature(for: Data(text.utf8)).base64URL
    let code = PairRequestCode.comparison(text)
    #expect(code.count == 8)
    let enrollment = RemoteEnrollment(claim: claim, signature: signature, code: code, service: "")
    try enrollment.validate(installation: "install", key: key, endpoint: url)
    #expect(throws: PairingProblem.changed) {
        try enrollment.validate(installation: "other", key: key, endpoint: url)
    }
    #expect(throws: PairingProblem.changed) {
        try enrollment.validate(installation: "install", key: server.rawRepresentation,
                                endpoint: url)
    }
    #expect(throws: PairingProblem.changed) {
        try enrollment.validate(installation: "install", key: key,
                                endpoint: url.appending(path: "x"))
    }
}

@Test func claimRetryReusesItsStagedOwnerAndRespectsPins() async throws {
    let server = Curve25519.Signing.PrivateKey()
    let key = Curve25519.Signing.PrivateKey().rawRepresentation
    let url = try #require(URL(string: "https://node.example:7443"))
    let account = try AccountId("acct_sample")
    func enrollment(_ proposal: String) throws -> RemoteEnrollment {
        let claim = try RemoteEnrollment.Claim(
            accountId: account, publicKeyEd25519: server.publicKey.rawRepresentation.base64URL,
            publicUrl: url, installationId: "install", proposalId: proposal,
            claimPublicKey: RemoteEnrollment.publicKey(key), expiresAt: 123_456_789
        )
        return RemoteEnrollment(claim: claim, signature: "", code: "", service: "")
    }
    let first = try enrollment("first").owner(reusing: nil)
    let staged = SyncedEnrollment(
        account: ServerAccount(id: account, name: "", endpoint: url, key: "key"),
        credentialId: first.credential, token: first.token, migrationSeq: 0
    )
    let retry = try enrollment("first").owner(reusing: staged)
    #expect(retry.credential == first.credential && retry.token == first.token)
    let next = try enrollment("second").owner(reusing: staged)
    #expect(next.credential != first.credential && next.token != first.token)
    let pinned = ServerAccount(id: account, name: "", endpoint: url,
                               key: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
                                   .base64URL)
    let root = testDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    await #expect(throws: PairingProblem.changed) {
        try await enrollment("first").complete(installation: "install", key: key, endpoint: url,
                                               enrollment: OwnerEnrollment(root: root),
                                               saved: [pinned])
    }
}

@Test func identityChallengeRejectsReplayAndPublisherCodeBindsAuthority() throws {
    let server = Curve25519.Signing.PrivateKey()
    let url = try #require(URL(string: "https://node.example:7443"))
    let nonce = Data(repeating: 1, count: 32).base64URL
    let key = server.publicKey.rawRepresentation.base64URL
    let message = ["meatbox-identity-v1", "acct", key, url.absoluteString, nonce]
        .joined(separator: "\n")
    let proof = try ServerIdentity(
        accountId: AccountId("acct"), accountDisplayName: "Server", publicUrl: url,
        publicKeyEd25519: key, challenge: nonce,
        signature: server.signature(for: Data(message.utf8)).base64URL
    )
    let owner = try proof.verify(nonce, at: url)
    #expect(throws: PairingProblem.changed) {
        try proof.verify(Data(repeating: 2, count: 32).base64URL, at: url)
    }
    let codes = ["publisher", "workflow_publisher"].flatMap { purpose in
        ["one", "two"].map { host in
            PairRequestCode.derive(requestId: "pair", account: owner, credentialId: "cred",
                                   tokenHash: "digest", purpose: purpose, environment: host)
        }
    }
    #expect(Set(codes).count == 4)
}

@Test func enrollmentKeychainGroupSkipsSimulatorAndInvalidValues() {
    struct Case {
        let raw: Any?
        let simulator: Bool
        let expected: String?
    }
    let cases = [
        Case(raw: "SIMTEAM123.com.meatbox.enrollment", simulator: true, expected: nil),
        Case(raw: "TEAM123456.com.meatbox.enrollment", simulator: false,
             expected: "TEAM123456.com.meatbox.enrollment"),
        Case(raw: "$(AppIdentifierPrefix)com.meatbox.enrollment", simulator: false, expected: nil),
        Case(raw: "com.meatbox.enrollment", simulator: false, expected: nil),
        Case(raw: nil, simulator: false, expected: nil),
    ]
    for entry in cases {
        let actual = EnrollmentKeychain.resolvedGroup(entry.raw, simulator: entry.simulator)
        #expect(actual == entry.expected)
    }
}

#if os(macOS)
    @Test func publisherNeedAndRunnerSelection() throws {
        func provider(
            _ kind: String, _ models: [String], runnable: Bool = true,
            enabled: Bool? = true, constraints: [String] = []
        ) -> JSONValue {
            var fields: [String: JSONValue] = [
                "driverKind": .string(kind), "providerInstanceId": .string(kind + "-id"),
                "canRunChildTask": .bool(runnable),
                "constraints": .array(constraints.map(JSONValue.string)),
                "models": .array(models.map { .object(["id": .string($0)]) }),
            ]
            fields["enabled"] = enabled.map(JSONValue.bool)
            return .object(fields)
        }
        typealias Runner = HostProviders.Runner
        let claude = provider("claudeAgent", ["claude-test"])
        let codex = provider("codex", ["muse-test", "gemini-test", "gpt-test"])
        let gpt = Runner(instance: "codex-id", model: "gpt-test")
        let wonder = provider("muse", ["muse-wonder-1.0"])
        let anthropic = Runner(instance: "claudeAgent-id", model: "claude-test")
        let muse = Runner(instance: "muse-id", model: "muse-test")
        let museOff = provider("muse", [], runnable: false, enabled: nil, constraints: [
            "No V2 provider adapter is registered.", "Provider instance is disabled.",
        ])
        let piSignedOut = provider("pi", [], runnable: false, enabled: nil,
                                   constraints: ["Provider is not authenticated."])
        let cases: [([JSONValue], (Bool, Runner?))] = [
            ([provider("muse", [], runnable: false), codex, claude], (true, anthropic)),
            ([codex], (false, gpt)),
            ([provider("codex", ["muse-test"])], (false, nil)),
            ([wonder, provider("muse", ["muse-test"])], (true, muse)),
            ([wonder], (true, Runner(instance: "muse-id", model: "muse-wonder-1.0"))),
            ([provider("muse", ["muse-test"], enabled: false), codex], (false, gpt)),
            ([museOff, codex], (false, gpt)),
            ([museOff, provider("muse", ["muse-test"], enabled: nil)], (true, muse)),
            ([piSignedOut], (true, nil)),
        ]
        for (providers, (needsPublisher, runner)) in cases {
            let result = try HostProviders(.object([
                "runtimeMode": .string("full-access"), "providers": .array(providers),
            ]))
            #expect(result.needsPublisher == needsPublisher)
            #expect(result.runner == runner)
        }
        #expect(throws: T3Error.denied) {
            try HostProviders(.object(["runtimeMode": .string("approval-required"),
                                       "providers": .array([claude])]))
        }
    }

    @Test func recordedT3AnswerWithMuseAndPiOffNeedsNoPublisher() throws {
        let file = contractRoot
            .appending(path: "fixtures/synthetic/t3/orchestrator-capabilities.json")
        let answer = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file))
        #expect(try HostProviders(answer).needsPublisher == false)
    }

    struct ReleaseHost {
        let home = testDirectory()
        let bin: URL
        let release: CLIRelease

        init(installed: Bool, corrupted: Bool = false, outcome: String = "updated") throws {
            bin = home.appending(path: ".local/share/meatbox/bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            func write(_ url: URL, _ script: String) throws {
                try script.write(to: url, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                                      ofItemAtPath: url.path)
            }
            try write(bin.appending(path: "curl"), """
            #!/bin/sh
            printf '%s' "$4" > "$HOME/download"
            cp "$HOME/archive" "$3"
            """)
            try write(home.appending(path: "meatbox"), """
            #!/bin/sh
            printf '%s\\n' "$@" >> "$HOME/arguments"
            if [ "$2" = update ]; then cp "$0" "$4"; echo '{"outcome":"\(outcome)"}'; fi
            """)
            let tar = Process()
            tar.executableURL = URL(filePath: "/usr/bin/tar")
            tar.arguments = ["-czf", home.appending(path: "archive").path, "-C", home.path,
                             "meatbox"]
            try tar.run()
            tar.waitUntilExit()
            if installed {
                try write(bin.appending(path: "meatbox"), "installed")
            }
            let archive = try Data(contentsOf: home.appending(path: "archive"))
            let digest = SHA256.hash(data: corrupted ? Data() : archive).hex
            release = .synthetic("0.3.0-pre.1", digest: digest)
        }

        func run(_ command: String) throws -> (status: Int32, output: String) {
            let shell = Process()
            let output = Pipe()
            shell.executableURL = URL(filePath: "/bin/sh")
            shell.arguments = ["-c", command]
            shell.environment = ["HOME": home.path, "PATH": "\(bin.path):/usr/bin:/bin"]
            shell.standardOutput = output
            try shell.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            shell.waitUntilExit()
            return (shell.terminationStatus, String(bytes: data, encoding: .utf8) ?? "")
        }

        func read(_ name: String) -> String? {
            try? String(contentsOf: home.appending(path: name), encoding: .utf8)
        }

        var binary: String? {
            read(".local/share/meatbox/bin/meatbox")
        }

        var leftovers: [String] {
            get throws {
                try FileManager.default.contentsOfDirectory(atPath: bin.path)
                    .filter { $0.hasPrefix(".") }
            }
        }
    }

    @MainActor @Test(arguments: [true, false], [true, false])
    func publisherCommandInstallsTheVerifiedRelease(installed: Bool, corrupted: Bool) throws {
        let host = try ReleaseHost(installed: installed, corrupted: corrupted)
        defer { try? FileManager.default.removeItem(at: host.home) }
        let url = "https://example.invalid/host's path"
        let account = "account $HOME"
        let key = "-key 'value'"
        let environment = "host; exit"
        let result = try host.run(LinkedHostSetup.publisherCommand(
            url: url, accountId: account, key: key, environment: environment,
            grant: "grant 'value'", release: host.release
        ))
        #expect(host.read("download")?.wholeMatch(
            of: /https:\/\/github.com\/ericlitman\/meatbox\/releases\/download\/(.*)\/(.*)/
        )?.1 == "v0.3.0-pre.1")
        #expect(try host.leftovers.isEmpty)
        #expect(result.output.isEmpty)
        guard !corrupted else {
            #expect(result.status != 0)
            #expect(host.read("arguments") == nil)
            #expect(host.binary == (installed ? "installed" : nil))
            return
        }
        #expect(result.status == 0)
        #expect(host.binary == host.read("meatbox"))
        #expect(host.read("arguments")?.components(separatedBy: "\n") == [
            "setup", "update", "--binary", host.bin.appending(path: "meatbox").path,
            "setup", "publisher", "--url", url, "--account-id", account,
            "--key=\(key)", "--environment-id", environment, "--grant=grant 'value'", "",
        ])
    }

    @MainActor @Test func updateSkipsHostsWithoutMeatbox() throws {
        let absent = try ReleaseHost(installed: false)
        defer { try? FileManager.default.removeItem(at: absent.home) }
        let result = try absent.run(absent.release.updateCommand())
        #expect(result.status == 0)
        #expect(result.output == #"{"outcome":"absent","release":""}"# + "\n")
        #expect(absent.read("download") == nil)

        let host = try ReleaseHost(installed: true)
        defer { try? FileManager.default.removeItem(at: host.home) }
        #expect(try host.run(host.release.updateCommand()).output
            == #"{"outcome":"updated"}"# + "\n")
    }

    @MainActor @Test(arguments: [
        ("updated", false, true, "next\n"),
        ("unmanaged", false, true, #"{"outcome":"unmanaged"}"# + "\n"),
        ("updated", true, false, ""),
    ])
    func installCommandContinuesUnlessTheProgramIsInUse(
        outcome: String, corrupted: Bool, succeeds: Bool, output: String
    ) throws {
        let host = try ReleaseHost(installed: true, corrupted: corrupted, outcome: outcome)
        defer { try? FileManager.default.removeItem(at: host.home) }
        let result = try host.run(host.release.installCommand(then: "echo next"))
        #expect((result.status == 0) == succeeds)
        #expect(result.output == output)
    }

    @Test func releaseNeedsAVersionAndEveryChecksum() {
        let archives = Dictionary(uniqueKeysWithValues: CLIRelease.platforms.map {
            ($0, String(repeating: "a", count: 64))
        })
        #expect(CLIRelease(version: "0.3.0-pre.1", archives: archives) != nil)
        for version in [nil, "", "0.3.0'; exit"] {
            #expect(CLIRelease(version: version, archives: archives) == nil)
        }
        for digest in [nil, "", "a'"] {
            var partial = archives
            partial["linux-x64"] = digest
            #expect(CLIRelease(version: "0.3.0", archives: partial) == nil)
        }
    }
#endif
