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
node --test scripts/ios-crashes.test.mjs
cargo build -p meatbox-cli
xcodebuild -project Apps/Meatbox.xcodeproj -scheme MeatboxMac \
  -destination 'platform=macOS' -derivedDataPath DerivedData build
xcodebuild -project Apps/Meatbox.xcodeproj -scheme MeatboxiOS \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath DerivedData build
```

A change to only agent guides or docs (`.md` files under `.agents/`, `.claude/` or `docs/`, and the
guide files at the root) runs `git diff --check` and no build, because CI runs the rest.

## Live proof

Check what you changed, on the surface it changed, once. A Mac change needs no iPhone check, and
an iPhone change needs no Mac check.

- **Builder:** run the changed flow once. Keep any script you made in the ticket's scratch folder
  and name it in your result.
- **Verifier:** run the changed flow on each surface it touches and try to break it. Start from the
  builder's scripts. Do not rerun the Gate that the workflow passed on this commit.
- **Merge conflict:** whoever resolves it runs the changed flow once and checks the files that both
  sides changed.
- **At release, not on tickets:** real iPhone, Device Farm, compatibility with an older release, the
  random smoke test, and the setup, pairing and settings walk-through. The
  [release checklist](../docs/release-checklist.md) covers them. Two exceptions: try a ticket
  about push, iCloud or signing on a real iPhone before merge, and run the smoke test for a ticket
  that changes the smoke test itself.

A brief that says where the smoke test runs names a host. It does not ask for a run.

Commands for each surface are in the
[`verify-meatbox` skill](../.claude/skills/verify-meatbox/SKILL.md#ticket-checks).

## Review and merge

Open a ready PR with the Linear issue and proof. Follow `.agents/babysit-pr.md`.
Mergify merges once the required checks and Unfret pass.

## Deploy or release

A merge needs no deploy and starts no release. To cut a release, follow
[docs/release-checklist.md](../docs/release-checklist.md).

## Ticket states after merge

Keep unverified work In Progress. Move the issue to Done after merge and live proof.

## Closeout

Record the merge, check results, live proof and any gaps. Remove the worktree you created.
