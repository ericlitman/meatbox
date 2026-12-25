# Meatbox verification map

This directory is the maintained source for verifying user-facing behavior in `MeatboxMac` and the embedded `meatbox` local service. Read this index before driving the app, then follow the matching feature file.

## Baseline preconditions

- Use a dedicated disposable macOS user account on `<test-host>` with an unlocked Aqua session (`CGSSessionScreenIsLocked != 1`).
- Confirm no `Meatbox` app process, `meatbox serve` process, or TCP port `7420` listener is running.
- Run `scripts/bombadil-mac.sh --doctor` and require every check to pass. Over SSH, run it with `--gui-wrapper <path>` through `test-mac-run <test-host> <label> -- ...` (see [Doctor](../SKILL.md#disposable-account-doctor)).
- Seed synthetic requests only from `fixtures/synthetic/walkthrough/manifest.json` and generated synthetic JSON against project `local`. Never use real workspace data or production accounts.
- Never drive an existing instance that was not started by the current verification run.

## Driving conventions

- Start each recipe from the baseline state unless its preconditions specify a clean or stubbed server state.
- Prefer Accessibility roles, accessible labels, and documented keyboard shortcuts (`Cmd+N`, `Cmd+,`, `Cmd+F`, `Cmd+R`, `Escape`, `Up`/`Down`/`Return`) over screen coordinates.
- For the verifier-only pre-PR smoke test required by `AGENTS.md` (Mac UI, sync, or local-service lifecycle changes), run `scripts/bombadil-mac.sh --disposable-account --duration 2m --run-limit 60s --out <output-dir>`. Builders leave this pass to the verifier (see [Who checks what](../SKILL.md#who-checks-what)). The two-minute healthy phase includes a disposable submission and setup navigation. A separate recovery test runs automatically after readback and teardown.
- Run CLI checks against the embedded helper (`Meatbox.app/Contents/Helpers/meatbox`) or built `target/debug/meatbox` with `MEATBOX_TOKEN`, `MEATBOX_URL`, and `MEATBOX_STATE_DIR` unset unless the recipe explicitly sets an isolated temp server.
- Keep proof artifacts in `<output-dir>` outside the repository. Cleanup removes processes and scratch state, never proof artifacts.

## Proof and skip reporting

- Capture both the user action and the resulting state, not only the final screen.
- Require exit `0`, all eleven coverage flags in `summary.txt`, zero violations and clean teardown. Save the numbered healthy traces, `meatbox-mac-recovery.bin`, four seed receipts, `seed-ids.json`, `post-run-readback.json` and `recovery-stub.jsonl`.
- CLI and stub-server proofs include the exact command, stdout, stderr, exit code, and observed UI or HTTP state.
- Report any unreachable path with the attempted command and the unmet precondition. Do not report a skipped entry point as verified through another path.

## Feature entry contract

Each feature file starts with an H1 title and one paragraph describing the user-visible behavior, followed by four H2 sections in this order:

1. `Sub-features` lists short IDs with one line per behavior.
2. `How to get to it (user POV)` lists every user entry point.
3. `Driving it with <harness>` starts with `Preconditions:` and pairs each user action with an exact command and observable result.
4. `Gotchas` lists traps that can waste or invalidate a verification run.

Keep internal implementation details out of the map. Record only user paths, stable handles, required state, commands, and observable proof.

## Features

- [Inbox and sync](./inbox-and-sync.md) covers opening Inbox, search, filters, brief and image inspection, disposable submission, answered history, refresh and stale-server retry.
- [Settings and local service](./settings-and-local-service.md) covers Settings, Local Service connection details, `/health`, and clean helper shutdown on quit.
- [Setup and discovery](./setup-and-discovery.md) covers first-run local installation, server chooser, pairing sheet, and isolated CLI pairing.
