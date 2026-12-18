---
name: verify-meatbox
description: "Verify the Meatbox macOS app and local service end to end using Bombadil macOS fuzzing and CLI proofs. Use when checking Mac UI startup, inbox sync, search, filters, decision cards, settings, local service lifecycle, or running pre-PR and pre-release macOS verification."
---

# Verify Meatbox

Drive the real `MeatboxMac` app and its embedded `meatbox` local service on a disposable macOS test account using `scripts/bombadil-mac.sh` and `scripts/bombadil/meatbox-mac.spec.ts`. Read [`features/README.md`](./features/README.md) before verifying an individual feature.

## Doctor

Run the read-only preflight check before launching or driving the app:

```sh
scripts/bombadil-mac.sh --doctor
```

When running over SSH into `<test-host>`, pass the GUI session wrapper from `bombadil-drivers`:

```sh
scripts/bombadil-mac.sh --doctor \
  --bombadil <path-to-bombadil> \
  --driver <path-to-bombadil-macos> \
  --gui-wrapper <path-to-run-in-gui-session.sh>
```

Doctor checks:

- macOS host with an unlocked Aqua console session for the current user (`CGSSessionScreenIsLocked != 1`).
- `bombadil` CLI and `bombadil-macos` driver are executable.
- `bombadil-macos --check-access` passes (Accessibility permission granted).
- No `Meatbox` app process, `meatbox serve` process, or TCP listener on port `7420` is running.

If `--check-access` fails on `<test-host>`, install `bombadil-macos` with `install-macapp-driver.sh` from `antithesishq/bombadil-drivers` (which signs the binary with a persistent local certificate so Accessibility approval survives rebuilds), then approve the installed binary in System Settings → Privacy & Security → Accessibility.

## Launch and isolation

`MeatboxMac` stores per-user state in `UserDefaults` (`com.meatbox.mac`), `~/.meatbox`, and `~/Library/Application Support/Meatbox`. Two GUI instances cannot run side by side under the same macOS user.

- Run verification only on a dedicated disposable macOS test account or test host. Never run against an operator's daily Meatbox account.
- Pass `--disposable-account` to `scripts/bombadil-mac.sh`. The script refuses to launch without it and refuses to start if `Meatbox`, `meatbox serve`, or any port `7420` listener is already active.
- Omit `--app` to build `cargo build -p meatbox-cli` and an unsigned `MeatboxMac` (`CODE_SIGNING_ALLOWED=NO`, isolated temp `DerivedData`, no local signing overrides) and verify both `Contents/Helpers/meatbox` and `Contents/Helpers/MeatboxHelper.app/Contents/MacOS/meatbox` exist. Pass `--app <path>` to test a prebuilt `Meatbox.app`.
- On a fresh disposable account, `scripts/bombadil-mac.sh` launches `Meatbox.app` once to initialize `~/.meatbox/server` and `~/.meatbox/active`, seeds two synthetic requests against project `local` (`fixtures/synthetic/walkthrough/manifest.json` plus a generated synthetic review card), and stops the bootstrap app cleanly before Bombadil starts.

## Drive

Run a pre-PR smoke pass (2 minutes total, 20 seconds per run):

```sh
scripts/bombadil-mac.sh --disposable-account \
  --duration 2m \
  --run-limit 20s \
  --out <output-dir>
```

Run a pre-release fuzz pass (10 minutes total, 30 seconds per run):

```sh
scripts/bombadil-mac.sh --disposable-account \
  --duration 10m \
  --run-limit 30s \
  --out <output-dir>
```

Add `--gui-wrapper <path-to-run-in-gui-session.sh>` when driving over SSH.

`scripts/bombadil/meatbox-mac.spec.ts` asserts on every state:

- `staysRunning`: target process remains alive.
- `staysResponsive`: Accessibility queries settle without timeout.
- `noCrashes`: zero `.ips`, jetsam, or signal crash events.
- `noHangs`: zero hang events, including recovered hangs.
- `noUnexpectedSystemAlerts`: zero system alerts and no `com.apple.accessibility.universalAccessAuthWarn` focus steal.
- `noFatalLogs`: zero `fatal` log entries, zero `os_log` `fault` entries, and zero Swift/AppKit/ObjC checker or signal fatals.
- `noInboxLoadError`: zero `"Couldn’t load inbox"` or `"Couldn't load inbox"` banners in visible windows.

Inspect any trace or violation after a run:

```sh
bombadil trace <output-dir>/meatbox-mac-0.bin
bombadil trace --json <output-dir>/meatbox-mac-0.bin
```

For feature-specific recipes beyond the healthy-inbox fuzz loop (including the stale-server HTTP 404 check and setup/discovery checks), follow [`features/README.md`](./features/README.md).

## Evidence

Save proof artifacts outside the repository (`--out <output-dir>` or the default unique `${TMPDIR:-/tmp}/meatbox-bombadil.XXXXXX` directory). A complete proof includes:

- The exact command and exit status from `scripts/bombadil-mac.sh`.
- `<output-dir>/summary.txt` showing runs, states, steps, max visible windows, zero violations, action breakdown, and coverage of Inbox, Settings, search, filters, and decision cards.
- The binary trace files (`<output-dir>/meatbox-mac-*.bin`) and seed receipts (`seed-walkthrough.json`, `seed-review.json`).
- For CLI or stub-server feature checks, the command, stdout/stderr, exit code, and observed UI state before and after the action.

Proof standards:

- Exercise the real user path (keyboard shortcuts, Accessibility controls, real local HTTP server). Do not rely on internal setters or test-only bypasses.
- Capture both the action and the resulting state, plus side effects (seeded requests, health endpoint responses, clean port `7420` release).
- Verify that evidence files in `<output-dir>` still exist after cleanup completes.

## Cleanup

`scripts/bombadil-mac.sh` installs `EXIT`, `INT`, and `TERM` traps before starting any process:

- Stops only PIDs started by the script (bootstrap app or seeding helper). Never uses broad `pkill`.
- Removes only its temporary scratch directory (`WORK_TMP`). Never deletes `<output-dir>`.
- After Bombadil exits, checks for any newly spawned `Meatbox` or `meatbox serve` process and any remaining listener on TCP port `7420`, failing the run if any survivor remains while preserving Bombadil's exit code.

To verify clean state manually after any verification run:

```sh
lsof -nP -iTCP:7420 -sTCP:LISTEN
scripts/bombadil-mac.sh --doctor
```

## Helpers

- [`scripts/bombadil-mac.sh`](../../../scripts/bombadil-mac.sh): Preflight doctor, optional unsigned build, disposable local account bootstrap and synthetic seeding, Bombadil campaign execution, survivor check, and trace coverage summary.
- [`scripts/bombadil/meatbox-mac.spec.ts`](../../../scripts/bombadil/meatbox-mac.spec.ts): Healthy-server Bombadil external TypeScript specification driving Inbox, Settings, search, filters, and decision cards while blocking destructive, account, service, and answer-submission controls.
- [`features/README.md`](./features/README.md): Maintained feature map for Inbox and sync, Settings and local service, and Setup and discovery.
