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
            _ kind: String, _ models: [String], runnable: Bool = true, enabled: Bool = true
        ) -> JSONValue {
            .object([
                "driverKind": .string(kind), "providerInstanceId": .string(kind + "-id"),
                "canRunChildTask": .bool(runnable), "constraints": .array([]),
                "enabled": .bool(enabled),
                "models": .array(models.map { .object(["id": .string($0)]) }),
            ])
        }
        typealias Runner = HostProviders.Runner
        let claude = provider("claudeAgent", ["claude-test"])
        let codex = provider("codex", ["muse-test", "gemini-test", "gpt-test"])
        let gpt = Runner(instance: "codex-id", model: "gpt-test")
        let wonder = provider("muse", ["muse-wonder-1.0"])
        let anthropic = Runner(instance: "claudeAgent-id", model: "claude-test")
        let muse = Runner(instance: "muse-id", model: "muse-test")
        let cases: [([JSONValue], (Bool, Runner?))] = [
            ([provider("muse", [], runnable: false), codex, claude], (true, anthropic)),
            ([codex], (false, gpt)),
            ([provider("codex", ["muse-test"])], (false, nil)),
            ([wonder, provider("muse", ["muse-test"])], (true, muse)),
            ([wonder], (true, Runner(instance: "muse-id", model: "muse-wonder-1.0"))),
            ([provider("muse", ["muse-test"], enabled: false), codex], (false, gpt)),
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

    @MainActor @Test(arguments: [true, false])
    func publisherCommandKeepsCompatibleBinary(installed: Bool) throws {
        let home = testDirectory()
        let bin = home.appending(path: ".local/share/meatbox/bin")
        let files = FileManager.default
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: home) }
        func stub(_ name: String, _ script: String) throws {
            let url = bin.appending(path: name)
            try ("#!/bin/sh\n" + script).write(to: url, atomically: true, encoding: .utf8)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        try stub("curl", #": > "$HOME/download"; exit 41"#)
        if installed {
            try stub("meatbox", """
            if [ "$*" = "setup publisher --help" ]; then exit 0; fi
            printf '%s\\n' "$@" > "$HOME/arguments"
            """)
        }
        let url = "https://example.invalid/host's path"
        let account = "account $HOME"
        let key = "-key 'value'"
        let host = "host; exit"
        let command = LinkedHostSetup.publisherCommand(url: url, accountId: account,
                                                       key: key, environment: host)
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = ["-c", command]
        shell.environment = ["HOME": home.path, "PATH": "\(bin.path):/usr/bin:/bin",
                             "TMPDIR": home.path]
        try shell.run()
        shell.waitUntilExit()
        #expect(shell.terminationStatus == (installed ? 0 : 41))
        #expect(files.fileExists(atPath: home.appending(path: "download").path) == !installed)
        let output = home.appending(path: "arguments")
        if installed {
            let arguments = try String(contentsOf: output, encoding: .utf8)
            #expect(arguments.components(separatedBy: "\n") == [
                "setup", "publisher", "--url", url, "--account-id", account,
                "--key=\(key)", "--environment-id", host, "",
            ])
        } else {
            #expect(!files.fileExists(atPath: output.path))
        }
    }

    enum PublisherCLI: String, Sendable {
        case lacking = "Usage: meatbox setup publisher"
        case granted = "      --grant <GRANT>"

        var script: String {
            """
            #!/bin/sh
            if [ "$*" = "setup publisher --help" ]; then echo '\(rawValue)'; exit 0; fi
            printf '%s\\n' "$@" > "$HOME/arguments"
            """
        }

        static func host(installed: Self?, release: Self, home: URL) throws -> URL {
            let bin = home.appending(path: ".local/share/meatbox/bin")
            let files = FileManager.default
            try files.createDirectory(at: bin, withIntermediateDirectories: true)
            func write(_ url: URL, _ script: String) throws {
                try script.write(to: url, atomically: true, encoding: .utf8)
                try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
            try write(bin.appending(path: "curl"), """
            #!/bin/sh
            printf '%s' "$4" > "$HOME/download"
            cp "$HOME/installer" "$3"
            """)
            try write(bin.appending(path: "sha256sum"), """
            #!/bin/sh
            echo "6c1658c0445dbdb594f02e202f0fc5d1486340d7862cf34d107f043c5f079ae1  $1"
            """)
            try write(home.appending(path: "installer"), """
            printf '%s\\n' "$@" > "$HOME/install"
            cp "$HOME/release" "$4/meatbox"
            """)
            try write(home.appending(path: "release"), release.script)
            if let installed {
                try write(bin.appending(path: "meatbox"), installed.script)
            }
            return bin
        }
    }

    @MainActor @Test(arguments: [
        (nil, .granted), (.lacking, .granted), (.granted, .lacking), (.lacking, .lacking),
    ] as [(PublisherCLI?, PublisherCLI)])
    func grantedPublisherInstallsPinnedRelease(
        installed: PublisherCLI?, release: PublisherCLI
    ) throws {
        let home = testDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let bin = try PublisherCLI.host(installed: installed, release: release, home: home)
        let shell = Process()
        shell.executableURL = URL(filePath: "/bin/sh")
        shell.arguments = ["-c", LinkedHostSetup.publisherCommand(
            url: "https://example.invalid", accountId: "account", key: "key",
            environment: "host", grant: "grant 'value'"
        )]
        shell.environment = ["HOME": home.path, "PATH": "\(bin.path):/usr/bin:/bin",
                             "TMPDIR": home.path]
        try shell.run()
        shell.waitUntilExit()
        let upgraded = installed != .granted
        let ready = upgraded ? release : installed
        #expect(shell.terminationStatus == (ready == .granted ? 0 : 1))
        func read(_ name: String) -> String? {
            try? String(contentsOf: home.appending(path: name), encoding: .utf8)
        }
        if upgraded {
            #expect(read("download") == "https://raw.githubusercontent.com/ericlitman/meatbox/"
                + "37f4846268ae3c568947304fbd31f4c88902ce81/scripts/install.sh")
            #expect(read("install") == "--version\nv0.1.2\n--install-dir\n\(bin.path)\n")
        } else {
            #expect(read("download") == nil)
        }
        let arguments = [
            "setup", "publisher", "--url", "https://example.invalid", "--account-id", "account",
            "--key=key", "--environment-id", "host", "--grant=grant 'value'", "",
        ]
        #expect(read("arguments") == (ready == .granted ? arguments.joined(separator: "\n") : nil))
    }
#endif
