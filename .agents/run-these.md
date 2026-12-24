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

## Live proof

Run the two-minute disposable-account Bombadil macOS smoke pass on `<test-host>`, a dedicated
disposable macOS test host whose `~/.meatbox` and `com.meatbox.mac` defaults no real Meatbox
setup uses. Never run `--disposable-account` on a host whose `~/.meatbox` holds a real
publisher profile. Build `meatbox-cli` (release) and unsigned `MeatboxMac` on `<build-host>`,
sync `Meatbox.app`, `scripts/`, and `fixtures/` to `<test-host>`, and run
`caffeinate -u -i -d -s scripts/bombadil-mac.sh --disposable-account --app <Meatbox.app> --duration 2m --run-limit 60s --gui-wrapper "$HOME/.local/bin/bombadil-run-in-gui-session"`
with pre- and post-run `--doctor` checks.

Run `cargo run -p meatbox-cli -- serve` and expect schema 1 at `http://127.0.0.1:7420`.
`curl http://127.0.0.1:7420/health` returns the app name, schema and endpoint as JSON.
`serve --check --bind invalid` exits 2.
Check `Meatbox.app/Contents/Helpers/meatbox --help` in the Mac products directory.
On Mac, open Settings → Advanced → Local Service → Connection details. On the simulator,
pair with a fresh owner device link for the local server, then open Settings → Account →
Connection details. Check the server name, schema, endpoint and Connected. Stop the server,
refresh each view and check for Unavailable. Confirm external links wait for Continue
and publisher offers cannot connect. On signed devices, verify an unpaired launch stays
silent and foreground pairing prompts once. Deny permission, return to the app and check
the blocked status. Allow alerts in system settings and return to the app. Send a request
and check the project, question and summary with previews visible.

## Review and merge

Open a ready PR with the Linear issue and proof. Follow `.agents/babysit-pr.md`.
Mergify merges once the required checks and Unfret pass.

## Deploy or release

This repository has no deployment or release step.

## Ticket states after merge

Keep unverified work In Progress. Move the issue to Done after merge and live proof.

## Closeout

Record the merge, check results, live proof and any gaps. Remove the worktree you created.
