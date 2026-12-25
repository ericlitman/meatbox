# Meatbox workflow

## Setup

Run commands from the repository root. Use Xcode 16 or later for the package and Mac app,
Xcode 26 or later for the iPhone app, an iPhone simulator, and rustup. The workspace pins
Rust 1.90.0 with rustfmt and Clippy. CI and the Gate pin SwiftFormat and SwiftLint in
`scripts/swift-tools.env`, run locally through `scripts/swift-tool.sh`.
Leave local signing overrides out of verification builds.

## Gate

```sh
scripts/swift-tool.sh swiftformat --lint .
scripts/swift-tool.sh swiftlint lint --strict
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
swift test
(cd web && pnpm install --frozen-lockfile && pnpm build:about && git diff --exit-code --stat)
cargo build -p meatbox-cli
xcodebuild -project Apps/Meatbox.xcodeproj -scheme MeatboxMac \
  -destination 'platform=macOS' -derivedDataPath DerivedData build
xcodebuild -project Apps/Meatbox.xcodeproj -scheme MeatboxiOS \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath DerivedData build
```

A change to only agent guides or docs (`.md` files under `.agents/`, `.claude/` or `docs/`, and the
guide files at the root) runs `git diff --check` and no build, because CI runs the rest.

## Live proof

The builder and the verifier own different checks. A session that does both jobs runs each check
once.

- **Builder (implementation, build, or fix lane):** exercise the changed flow once, live, on the
  cheapest surface that shows it. Leave verification scripts, Bombadil and device runners, the
  random macOS smoke test, and any device matrix to the verifier. No device matrix.
- **Verifier (independent verification lane):** own the full live proof on every surface that the
  change touches, and only those. Skip checks for untouched surfaces.
- **Gate:** run it once per commit. The builder still runs the Gate as its brief directs. When the
  brief says that the workflow already passed the Gate on this commit, the verifier does not run it
  again; the verifier may run one focused test to prove a finding.
- **Random macOS smoke test (`AGENTS.md`):** required for Mac UI, sync, or local-service lifecycle
  changes, and run only by the verifier. Any line in `AGENTS.md` or a lane brief naming where the
  smoke test runs (for example, "Run the smoke test on `<test-host>`") only names the host for the
  verifier's run; the builder does not run it.
- **Real iPhone:** use one only for what the simulator cannot prove (push, iCloud, signed
  entitlements, real gestures, or performance), or when the ticket asks for it. Start that run
  first and run the other checks while it waits.
- **Compatibility with an older release:** check only when the ticket asks for it or the changed
  code touches the wire contract.
- **Connection details walk:** walk Settings → Connection details only for changes to pairing, the
  server, or those Settings screens.

The verifier selects from these checks by what changed:

**Mac UI, sync, or local-service lifecycle (verifier only, per `AGENTS.md`).** Run the two-minute
disposable-account Bombadil macOS smoke pass on `<test-host>`, a dedicated
disposable macOS test host whose `~/.meatbox` and `com.meatbox.mac` defaults no real Meatbox
setup uses. Never run `--disposable-account` on a host whose `~/.meatbox` holds a real
publisher profile. Build `meatbox-cli` (release) and unsigned `MeatboxMac` on `<build-host>`,
sync `Meatbox.app`, `scripts/`, and `fixtures/` to `<test-host>`, and run
`caffeinate -u -i -d -s scripts/bombadil-mac.sh --disposable-account --app <Meatbox.app> --duration 2m --run-limit 60s --gui-wrapper "$HOME/.local/bin/bombadil-run-in-gui-session"`
with pre- and post-run `--doctor` checks.

**iPhone UI or simulator.** Follow `.claude/skills/verify-meatbox/ios.md` on a dedicated iOS
simulator for ordinary iPhone changes. Reserve a real iPhone for what the simulator cannot prove or
what the ticket asks for.

**Server or CLI.** Run `cargo run -p meatbox-cli -- serve` and expect schema 1 at
`http://127.0.0.1:7420`. `curl http://127.0.0.1:7420/health` returns the app name, schema and
endpoint as JSON. `serve --check --bind invalid` exits 2.

**Embedded helper or Mac packaging.** Check `Meatbox.app/Contents/Helpers/meatbox --help` in the
Mac products directory.

**Pairing, the server, or the Connection details screens.** On Mac, open Settings → Advanced →
Local Service → Connection details. On the simulator, pair with a fresh owner device link for the
local server, then open Settings → Account → Connection details. Check the server name, schema,
endpoint and Connected. Stop the server, refresh each view and check for Unavailable.

**External links or publisher offers.** Confirm external links wait for Continue and publisher
offers cannot connect.

**Notifications or their permission (signed devices / real iPhone when required above).** On signed
devices, verify an unpaired launch stays silent and foreground pairing prompts once. Deny
permission, return to the app and check the blocked status. Allow alerts in system settings and
return to the app. Send a request and check the project, question and summary with previews visible.

## Review and merge

Open a ready PR with the Linear issue and proof. Follow `.agents/babysit-pr.md`.
Mergify merges once the required checks and Unfret pass.

## Deploy or release

This repository has no deployment or release step.

## Ticket states after merge

Keep unverified work In Progress. Move the issue to Done after merge and live proof.

## Closeout

Record the merge, check results, live proof and any gaps. Remove the worktree you created.
