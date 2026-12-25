---
name: verify-meatbox
description: "Verify the Meatbox macOS app and local service end to end using Bombadil macOS fuzzing and CLI proofs. Use when checking Mac UI startup, inbox sync, search, filters, decision cards, settings, local service lifecycle, checking the flow a ticket changed, or running the nightly or release smoke test."
---

# Verify Meatbox

For a ticket, start with [Ticket checks](#ticket-checks). The feature steps are in
[`features/README.md`](./features/README.md) and the simulator steps are in [`ios.md`](./ios.md).

The `scripts/bombadil-mac.sh` campaigns below cover the whole app, for a release, a nightly run or
a ticket that changes the smoke test. `--fixtures` drives isolated decision cards.
`--disposable-account` drives the real local service and recovery on a disposable macOS test
account.

## Ticket checks

[Live proof](../../../.agents/run-these.md#live-proof) says who checks what. Use only the entry for
the surface that changed, and drive only the changed flow. The fuzz campaigns below cover the whole
app. Run them nightly, at release, or for a ticket that changes them.

- **Mac UI:** build unsigned `MeatboxMac`. On the
  [disposable account](#disposable-account-launch-and-isolation), with no Meatbox running, launch
  `Meatbox.app` normally and open the changed screen. For Inbox, decision cards or the notch, launch
  `<Meatbox.app>/Contents/MacOS/Meatbox --demo-fixtures "$PWD/fixtures/synthetic/decision-cards/inbox.json"`
  instead.
- **Mac sync or local service:** launch `Meatbox.app` normally on the disposable account and drive
  the changed flow by hand. The matching file in [`features/README.md`](./features/README.md#features)
  gives the expected result.
- **iPhone UI:** follow [Ticket check](./ios.md#ticket-check) in [`ios.md`](./ios.md).
- **Server or CLI:** in a private empty directory (`umask 077`), run
  `MEATBOX_STATE_DIR=<empty-dir> cargo run -p meatbox-cli -- serve --bind 127.0.0.1:17420 --bootstrap-owner`,
  then call the changed endpoint or command. `curl -fsS http://127.0.0.1:17420/health` returns the
  app name, schema 1 and the endpoint. For authenticated calls, pass the printed `MEATBOX_TOKEN`
  with `MEATBOX_URL=http://127.0.0.1:17420`. Never use the default state directory on a host with a
  real Meatbox setup.
- **Embedded helper, Mac packaging or Mac Connection details:** follow the matching step in
  [`features/settings-and-local-service.md`](./features/settings-and-local-service.md). For
  Connection details, also stop the server, refresh, and check for `Unavailable`.
- **iPhone pairing or Connection details:** pair the simulator with a fresh owner device link for
  the throwaway server. In Settings → Account → Connection details, check the server name, schema,
  endpoint and `Connected`. Stop the server, refresh, and check for `Unavailable`.
- **External links or publisher offers:** confirm external links wait for `Continue`, and publisher
  offers cannot connect.
- **Push, iCloud or signing:** use a signed build on a real iPhone. For notifications, verify an
  unpaired launch stays silent and foreground pairing prompts once. Deny permission, return to the
  app and check the blocked status. Allow alerts in system settings and return. Send a request and
  check the project, question and summary with previews visible.

Mac campaigns run `bombadil external fuzz --swarm --parallelism 1`. Use `--no-swarm` to debug
with all actions available. Recovery, replay and shrink never use swarm. Add `--cgevent-clicks`
to exercise pointer hit-testing where a control has a clickable center. The driver may fall back
to `AXPress`. Keep other windows clear of the target. The generators scroll toward controls
outside the viewport before pressing them.

## Isolated fixture campaign

Run the fixture doctor before driving the Mac app. Over SSH add
`--gui-wrapper "$(command -v bombadil-run-in-gui-session)"` to each command.

```sh
scripts/bombadil-mac.sh --fixtures --doctor
scripts/bombadil-mac.sh --fixtures --duration 2m --run-limit 60s --out <empty-dir>
```

The doctor checks the unlocked Aqua session, Bombadil version, Accessibility, absence of a
running Meatbox GUI and absence of a macOS system dialog on screen (`UserNotificationCenter`,
`CoreServicesUIAgent`, `SecurityAgent` or `universalAccessAuthWarn`). Fixture mode omits the main
menu. It launches `--demo-fixtures` with a temporary account. The harness skips account defaults,
`~/.meatbox`, helper startup and port 7420 checks. Keep `fixtures/inbox.json`, `fixtures/blobs/`,
`run-meta.json`, the numbered `meatbox-mac-fixtures-*.bin` traces and `summary.txt` together. The
app needs the recorded inbox path for replay. Each run starts with the same 12 synthetic requests.

Require exit 0, nonzero states, `Violations: 0` and every coverage flag set to `yes`.

- `choice`, `response`, `permission`, `subset`, `rank`, `rate`, `build_check` and each corresponding
  `_receipt` flag require opening the reader, submitting an answer and seeing a matching receipt.
  `Send` opens the next counted open card, matching the active filter first and then unfiltered
  `To answer` order. When none remain, a connected attached notch closes, while offline or
  detached surfaces return to Inbox. The receipt counts only on that submit or when the run reopens the card's
  own row from Inbox. Permission review cancels authorization before declining.
- `artifact`, `unsupported`, `artifact_read_only` and `unsupported_read_only` cover the reference
  image and the schema-2 sheet. `incomplete_disabled` covers the choice, response, build, ranking,
  rating and Ask back forms. The clip requires a rating. An empty subset is valid.
- `legacy_static`, `html_source`, `comparison`, `media_playback` and `blind_study` require the
  archival print table, literal HTML markup, image inspection, Play changing to Pause and both
  blind samples. `ask_back`, `correction`, `detach` and `reattach` cover the clarification, updated
  response and return from the titled review window.
- `talk_it_through` and `focus_recovered` require pressing Talk it through on the archival table,
  observing another app take focus or the panel close, then seeing a usable foreground Meatbox
  window in the same trace. Only waits, activation and reopening Inbox may intervene. Cancel
  dismisses the unavailable conversation sheet without earning coverage. A later failed recovery
  fails the run. `focusRecovers` allows five seconds to regain focus outside the collapsed hover.
- `chaos_press` requires an applied press after all 12 cards, hover and the conversation step.
  Chaos Monkey discovers enabled controls inside the active window and scroll viewports.
  An open menu limits discovery to its items. Exploration skips submissions, external links,
  destructive actions and preference changes.
- `hover` requires an applied Hover on the collapsed Open Meatbox button followed by the
  Open Inbox peek button. The pill must be visible and Preview on hover enabled. The test leaves
  preferences alone. A peek already visible at launch cannot prove the transition.
- `peek_step` requires an applied press on Next request that moves the open peek from `1 of N`, with
  Previous request disabled, to `2 of N`, with Previous request enabled. The peek must stay open.
  The run then presses Open Inbox. The driver can press through Accessibility, so check separately
  with a real pointer that the peek closes when the pointer leaves after an arrow click.
- `window_raise` and `window_close` require raising the detached field notes window, observing
  it as main or focused, then closing it and observing its disappearance. The borderless notch
  panel has no window close button.

Match each applied action to the preceding `fixtureControls` paths and resulting `fixture`
snapshot within the same trace. The fixture specification also rejects action errors, truncated
Accessibility trees, active archival scripts, rendered literal HTML and failed evidence loads.
Use `--fixtures --doctor` again after the run.

## Disposable account doctor

Run the read-only preflight check before launching or driving the app:

```sh
scripts/bombadil-mac.sh --doctor
```

`scripts/bombadil-mac.sh` discovers `bombadil` and `bombadil-macos` on `PATH` automatically (overridable via `--bombadil`/`BOMBADIL` and `--driver`/`BOMBADIL_MACOS_DRIVER`), so both flags can be omitted when those binaries are installed on `PATH` (for example in `~/.local/bin`). `--gui-wrapper` (or `BOMBADIL_GUI_WRAPPER`) has no automatic `PATH` lookup and must be an executable file path (for example `--gui-wrapper "$(command -v bombadil-run-in-gui-session)"`).

When running over SSH into `<test-host>`, pass an executable GUI session wrapper path from `bombadil-drivers` (and `--bombadil`/`--driver` only if those binaries are not on `PATH`):

```sh
scripts/bombadil-mac.sh --doctor \
  --gui-wrapper "$(command -v bombadil-run-in-gui-session)"
```

Doctor checks:

- macOS host with an unlocked Aqua console session for the current user (`CGSSessionScreenIsLocked != 1`).
- `bombadil` CLI and `bombadil-macos` driver are executable, and `bombadil --version` prints exactly `bombadil 0.9.0`.
- `bombadil-macos --check-access` passes (Accessibility permission granted).
- No `Meatbox` app process, `meatbox serve` process, or TCP listener on port `7420` is running. A failed `ps` or `lsof` probe fails the check.
- No macOS system dialog owned by `UserNotificationCenter`, `CoreServicesUIAgent`, `SecurityAgent` or `universalAccessAuthWarn` is on screen. A failed window probe fails the check.

Build both tools from these exact commits:

- `antithesishq/bombadil` branch `uzaaft/dev/external-drivers` at `9332fc4fdf07f5ad93e98d9ba52f81a9f0227b9a` (`bombadil 0.9.0`).
- `antithesishq/bombadil-drivers` at `b1470003cfb1a99acbc633831697434db3ffadd4` (`bombadil-macos`).

If `--check-access` fails on `<test-host>`, install `bombadil-macos` with `install-macapp-driver.sh` from `antithesishq/bombadil-drivers` (which signs the binary with a persistent local certificate so Accessibility approval survives rebuilds), then approve the installed binary in System Settings → Privacy & Security → Accessibility.

## Disposable account launch and isolation

`MeatboxMac` stores per-user state in `UserDefaults` under the bundle's `CFBundleIdentifier` (`com.meatbox.mac` for the default build), `~/.meatbox`, and `~/Library/Application Support/Meatbox`. Two GUI instances cannot run side by side under the same macOS user.

- Run verification only on a dedicated disposable macOS test account or test host. Never run against an operator's daily Meatbox account, or on any host whose `~/.meatbox` or `com.meatbox.mac` defaults belong to a real Meatbox setup or hold a real publisher profile. Never pass `--disposable-account` on such a host. Build release `meatbox-cli` and unsigned `MeatboxMac` on `<build-host>`, sync `Meatbox.app`, `scripts/`, and `fixtures/` to `<test-host>`, and pass `--app <path/to/Meatbox.app>` and `--gui-wrapper "$(command -v bombadil-run-in-gui-session)"` under `caffeinate -u -i -d -s` so the display stays unlocked during the run.
- Pass `--disposable-account` to `scripts/bombadil-mac.sh`. The script refuses to launch without it and refuses to start if `Meatbox`, `meatbox serve`, or any port `7420` listener is already active. It checks again after the build, before it launches anything.
- One run at a time per macOS user: the script holds `${TMPDIR:-/tmp}/meatbox-bombadil-<uid>.lock` until it exits. If a killed run leaves the directory behind, remove it after confirming no run is active.
- Use a fresh empty `--out` directory for every campaign, replay and shrink. Omit it to allocate a unique temporary directory.
- The script unsets `MEATBOX_STATE_DIR`, `MEATBOX_URL`, and `MEATBOX_TOKEN` at startup, so the app, its helper, and the seeding CLI share `~/.meatbox`.
- Omit `--app` to build `cargo build --release -p meatbox-cli` (the build embeds `target/release/meatbox` before `target/debug/meatbox`) and an unsigned `MeatboxMac` (`CODE_SIGNING_ALLOWED=NO`, isolated temp `DerivedData`, no local signing overrides) and verify both `Contents/Helpers/meatbox` and `Contents/Helpers/MeatboxHelper.app/Contents/MacOS/meatbox` exist. Pass `--app <path>` to test a prebuilt `Meatbox.app`.
- On first launch the app initializes the disposable server and CLI profile. Before seeding or reading back requests, the script checks that the CLI profile and the first saved Mac account share the managed account ID and `http://127.0.0.1:7420` endpoint.
- The CLI reuses open synthetic requests in project `local` and creates missing ones. The chart, checklist and layout proof stay open. The disposable question ends with a campaign tag such as `[bmb-1a2b3c4d]`, and only that question accepts an automated answer. An open tagged request is reused, otherwise a new tag is drawn. Each successful campaign adds one answered request to history.
- The bootstrap app or seed helper stops before fuzzing. During healthy runs the app owns its foreground helper. After clean shutdown, the script starts the helper briefly for CLI readback and stops it before binding the recovery stub.

## Drive the local service

The driver enables web accessibility. `--duration` covers healthy fuzzing only. One separate 20-second stale-server test follows.

The smoke test is two minutes of healthy fuzzing with a 60-second run limit, with pre- and post-run `--doctor` checks. Run it at release, or for a ticket that changes the smoke test.

```sh
scripts/bombadil-mac.sh --disposable-account \
  --duration 2m \
  --run-limit 60s \
  --out <output-dir>
```

Add `--gui-wrapper <path-to-run-in-gui-session.sh>` when driving over SSH.

All three specifications check the following properties.

- `noActionErrors` rejects any driver action error.
- `noTreeTruncation` rejects incomplete Accessibility trees, including depth truncation.
- `staysRunning`: target process remains alive.
- `staysResponsive`: Accessibility queries settle without timeout.
- `noCrashes`: zero `.ips`, jetsam, or signal crash events.
- `noHangs`: zero hang events, including recovered hangs and all post-launch events. On state 0 only, responsive `ax_attr_AXExtrasMenuBar` launch-probe artifacts (`recovered: false`, `< 500 ms` from `bombadil-macos`) are excluded.
- `noUnexpectedSystemAlerts`: zero system alerts and no `com.apple.accessibility.universalAccessAuthWarn` focus steal.
- `noFatalLogs`: zero `fatal` log entries, zero `os_log` `fault` entries, and zero messages containing `Fatal error:`, `Precondition failed:`, `Assertion failed:`, `EXC_BAD_ACCESS`, `EXC_CRASH`, `SIGABRT`, `SIGSEGV`, `SIGTRAP`, or `SIGBUS`. Diagnostics such as `AttributeGraph:` and `Thread Performance Checker:` warnings do not fail it.

Healthy runs also fail on either spelling of “Couldn’t load inbox” or “Server update required” (`noInboxLoadError`). Recovery expects “Server update required” with the recovery sentence and an enabled `Try Again`. It rejects either spelling of “Couldn’t load inbox” and raw `serverUpdateRequired` (`noRawInboxLoadError`).

Only healthy runs request the main menu. The reducer checks each scripted transition against
the applied action, target and later state in the same trace. Only Wait actions may intervene.

- `focusRecovers` requires Meatbox to regain foreground focus within five seconds. Recovery
  presses the collapsed pill or peek button when visible and falls back to Activate otherwise.
- `chaos_press` requires a successful exploration press on a path in the preceding
  `controls.chaosControls` snapshot. Healthy runs use the same Chaos Monkey discovery as
  fixtures and also exclude Record cobalt and Record amber. Both summaries list pressed roles
  and labels.
- `searchFilters` and `searchResets` check a no-match query and restored rows. Exploration
  uses TypeText and SetValue with generated text and boundary values.
- `toAnswerIsolated`, `answeredIsolated`, `referenceIsolated` and `allSectionsRestored` check
  section headings and filter scope. Reference can be empty.
- `cobaltEnablesSend` requires selected Cobalt, no selected Amber and enabled Send.
  `sendShowsReceipt` requires `Send` to open the next counted open card, matching the active
  filter first and then unfiltered `To answer` order. When none remain, a connected attached
  notch must close, while offline or detached surfaces return to Inbox. `send_receipt`,
  `answered_history`, CLI/server readback, and attached-close proof are separate assertions.
  `send_receipt` passes on the Cobalt receipt, or when reopening the current seeded answered row
  from Inbox shows its Cobalt receipt in the same trace. `answered_history` requires that reopen.
  Rows and receipts from earlier campaign tags never count. CLI readback also checks the seeded
  request ID.
- `expandShowsBrief` and `doneReturnsToCard` check the HTML sheet and return to the reader.
- `menuOpensInbox` and `menuOpensSettings` exercise File → Open Inbox and Meatbox → Settings….
  `settingsRaised` and `settingsClosed` check the titled Settings window.
- Recovery checks `retryKeepsBanner` after Try Again. The update banner must return on a
  responsive app. The reducer also requires the matching identity POST.

Inspect any trace or violation after a run:

```sh
bombadil trace <output-dir>/meatbox-mac-0.bin
bombadil trace --json <output-dir>/meatbox-mac-0.bin
bombadil trace --json <output-dir>/meatbox-mac-recovery.bin
```

Use the [feature map](./features/README.md) for individual checks and manual pairing, permission and discovery proofs.

## Local service evidence

Save proof artifacts outside the repository (`--out <output-dir>` or the default unique `${TMPDIR:-/tmp}/meatbox-bombadil.XXXXXX` directory). A complete campaign proof includes:

- The exact command and exit status from `scripts/bombadil-mac.sh`.
- `summary.txt` with nonzero states, zero violations and all coverage flags set to `yes`. Missing coverage, unreadable traces, a failed readback or a surviving process fails the campaign.
- The numbered healthy traces and `meatbox-mac-recovery.bin`. Match each applied action to the preceding state's named snapshot (`controls` and `surface`, or `retryControls` and `banner`) and the resulting state. Never join steps across traces.
- `seed-ids.json`, the four `seed-<name>.json` receipts and `post-run-readback.json`. The disposable outcome must be answered with `cobalt`. The other three requests must still be open.
- `recovery-stub.jsonl` with an unauthenticated identity POST during the retry step and no sync requests. The stub logs only the presence of Authorization.

Proof standards:

- Exercise the real user path (keyboard shortcuts, Accessibility controls, real local HTTP server). Do not rely on internal setters or test-only bypasses.
- Capture both the action and the resulting state, plus side effects (seeded requests, health endpoint responses, clean port `7420` release).
- Verify that evidence files in `<output-dir>` still exist after cleanup completes.

## Cleanup

`scripts/bombadil-mac.sh` installs `EXIT`, `INT`, and `TERM` traps before starting any process:

- Sends `SIGTERM` only to PIDs started by the script (Bombadil, bootstrap app, managed helper or recovery stub) and waits for each to exit. Never uses broad `pkill` or `SIGKILL`.
- Removes only its temporary scratch directory (`WORK_TMP`) and its lock. Never deletes `<output-dir>`.
- Between phases and after recovery, waits while the only remaining processes are orphaned `meatbox serve` helpers finishing their stdin-EOF shutdown. Any `Meatbox` process, any other `meatbox serve` process, or any port `7420` listener fails the run, and Bombadil's exit code takes precedence.

To verify clean state manually after a disposable account run:

```sh
lsof -w -nP -iTCP:7420 -sTCP:LISTEN
scripts/bombadil-mac.sh --doctor
```

## Nightly fuzzing triage

For unattended nightly runs on a dedicated disposable macOS test host:

1. Verify the checkout is clean on `main`, run `git fetch origin main` and `git merge --ff-only origin/main`, and confirm `HEAD` equals `origin/main`. Never switch branches, stash, reset, kill unrelated processes, or remove another run's lock.
2. Run the 10-minute campaign, passing `--gui-wrapper <executable-path>` when outside the interactive Aqua console:

   ```sh
   scripts/bombadil-mac.sh --disposable-account --duration 10m --run-limit 60s
   ```

   Preserve the campaign exit status, and always run `scripts/bombadil-mac.sh --doctor` afterward (with the same `--gui-wrapper` if used) even if the campaign failed.
3. Require all of the following for a pass:
   - Campaign exit `0` and post-run `--doctor` exit `0`.
   - Valid `summary.txt` with non-zero `States`, `Violations: 0`, and every coverage flag set to `yes`.
4. Treat any non-zero exit, missing coverage, teardown failure, or pre-trace failure (lock, preflight, build, or seeding) as a failure:
   - Inspect failing traces with `bombadil trace --json <trace>` when present.
   - Search Linear live before filing to avoid duplicates:

     ```sh
     linear-pp-cli issues search "<symptom>" --team MEAT --data-source live --agent
     ```

   - Update a matching open issue, or create a new `MEAT` issue containing the tested SHA, failing stage, exact command, campaign and `--doctor` exit statuses, `summary.txt` or diagnostic output, and artifact paths.

### Replay, shrink and screenshots

Use a different empty output directory for each command. For example, from the repository root
with `TRACE` set to a failing fixture trace and `OUT` set to a new directory prefix, run these
commands on the same Mac.

```sh
scripts/bombadil-mac.sh --reproduce "$TRACE" --out "$OUT-replay"
scripts/bombadil-mac.sh --shrink "$TRACE" --property noFatalLogs --out "$OUT-shrink"
scripts/bombadil-mac.sh --reproduce "$TRACE" --screenshots --out "$OUT-images"
bombadil trace --screenshots "$OUT-extracted" "$OUT-images/meatbox-mac-reproduce.bin"
```

Choose the property named in the violation. Omit `--property` for a single violated property.
Only shrink accepts `--time-limit`, for example `--time-limit 10m`. A short limit can interrupt
calibration. Replay and shrink restore the specification and driver flags from `run-meta.json`.
If the original run passed `--gui-wrapper` or `--app`, pass the same flag again. Otherwise omit
it; omitting `--app` rebuilds the app. The harness reads the specification from the trace's first
state. Supply `--spec healthy`, `--spec recovery` or `--spec fixtures` for a trace without one.
Use `--cgevent-clicks` for an older trace that used pointer clicks. Conflicting settings fail before launch. Healthy and recovery traces still require
`--disposable-account` on a disposable test account.

Fuzzing omits screenshots unless you pass `--screenshots`. Replay and shrink capture them when
Screen Recording is granted, otherwise they warn and continue. Explicit `--screenshots` fails
without permission. The harness extracts images into `screenshots/` whenever it writes
`meatbox-mac-reproduce.bin` or `meatbox-mac-shrink.bin`, including on a violation. Check the exit
status and keep the original trace.

## Helpers

- [`scripts/bombadil-mac.sh`](../../../scripts/bombadil-mac.sh): Preflight doctor, optional unsigned build, disposable local account bootstrap and synthetic seeding, Bombadil campaign execution, survivor check, and trace coverage summary.
- [Fixture specification](../../../scripts/bombadil/meatbox-mac-fixtures.spec.ts) drives the
  [assembled inbox and trace summary](../../../scripts/bombadil/mac-fixtures.py).
- [Healthy specification](../../../scripts/bombadil/meatbox-mac.spec.ts) drives seeded readers, Inbox controls and setup navigation. It allows `Send` only for the disposable cobalt answer.
- [Recovery specification](../../../scripts/bombadil/meatbox-mac-recovery.spec.ts) presses `Try Again` against the stale-server stub. [Shared checks](../../../scripts/bombadil/meatbox-mac.ts) cover app health and active window selection.
- [`features/README.md`](./features/README.md): Maintained feature map for Inbox and sync, Settings and local service, and Setup and discovery.
