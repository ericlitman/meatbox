#if os(macOS)
    import Foundation

    public struct CLIRelease: Sendable, Equatable {
        static let platforms = ["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64"]
        public static let current = CLIRelease(Bundle.main)

        public let version: String
        private let archives: [String: String]

        init?(version: String?, archives: [String: String]?) {
            guard let version, let archives,
                  version.wholeMatch(of: /[0-9A-Za-z.+-]+/) != nil,
                  Self.platforms.allSatisfy({
                      archives[$0]?.wholeMatch(of: /[0-9a-f]{64}/) != nil
                  }) else { return nil }
            self.version = version
            self.archives = archives
        }

        init?(_ bundle: Bundle) {
            self.init(
                version: bundle.object(forInfoDictionaryKey: "MeatboxRelease") as? String,
                archives: bundle
                    .object(forInfoDictionaryKey: "MeatboxArchives") as? [String: String]
            )
        }

        public func installCommand() -> String {
            let digests = Self.platforms.map { "\($0)) sum=\(archives[$0] ?? "");;" }
                .joined(separator: "\n")
            return #"""
            sh -c '
            set -e
            case "$(uname -s)" in Darwin) os=darwin;; Linux) os=linux;; *) os=unsupported;; esac
            case "$(uname -m)" in \#
            arm64|aarch64) arch=arm64;; x86_64|amd64) arch=x64;; *) arch=unsupported;; esac
            case "$os-$arch" in
            \#(digests)
            *) echo "Meatbox has no build for this host." >&2; exit 1;;
            esac
            bin="$HOME/.local/share/meatbox/bin"
            mkdir -p "$bin"
            tmp=$(mktemp -d "$bin/.update.XXXXXX")
            trap "rm -rf \"\$tmp\"" EXIT
            curl -fsSL -o "$tmp/archive" \#
            "https://github.com/ericlitman/meatbox/releases/download/\#
            v\#(version)/meatbox-$os-$arch.tar.gz"
            if command -v sha256sum >/dev/null; then got=$(sha256sum "$tmp/archive")
            else got=$(shasum -a 256 "$tmp/archive"); fi
            test "${got%% *}" = "$sum" || {
            echo "The Meatbox download does not match its checksum." >&2; exit 1; }
            test "$(tar -tzf "$tmp/archive")" = meatbox
            tar -xzf "$tmp/archive" -C "$tmp" meatbox
            "$tmp/meatbox" setup update --binary "$bin/meatbox"
            '
            """#
        }

        public func installCommand(then command: String) -> String {
            """
            out=$(\(installCommand())) && \
            case "$out" in *unmanaged*) printf '%s\\n' "$out";; *) \(command);; esac
            """
        }

        @MainActor func updateCommand() -> String {
            """
            if test -x \(LinkedHostSetup.binary); then
            \(installCommand())
            else echo '{"outcome":"absent","release":""}'; fi
            """
        }
    }
#endif
