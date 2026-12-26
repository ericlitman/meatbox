# Setup and discovery

Setup initializes a local Meatbox server on first launch or connects to another server by pairing link or local network discovery.

## Sub-features

- `setup-first-run-local` bootstraps a local server (`~/.meatbox/server`), writes `~/.meatbox/active`, and saves the local owner account when launched on a clean disposable account with no existing server.
- `setup-server-chooser` presents server selection (`Set up Meatbox` / `Choose your Meatbox server`) and `Use server on another host…` when entering setup, starting Bonjour `_meatbox._tcp` browsing while the server chooser, `Server on another host`, or `Device approval` screen is visible (including when a paired user enters via `Configure Server…`) and stopping browsing cleanly when leaving setup via the header's `Inbox` button.
- `setup-pairing-sheet` opens the pairing sheet from `Settings → Account → Add Account…` or a `meatbox://pair` URL, starts Bonjour `_meatbox._tcp` browsing while visible, and stops browsing cleanly when leaving pairing via `Cancel` (or `Escape` to collapse).
- `setup-cli-pairing` creates, inspects, and joins a pairing offer with the `meatbox` CLI against an isolated loopback server.

## How to get to it (user POV)

- Launch `Meatbox.app` on an unpaired macOS account (no saved `accounts` in `com.meatbox.mac` defaults).
- From an already-paired account, open `Settings → Account → Configure Server…` to enter setup (or `Continue setup` while a setup session is in progress), or open `Settings → Account → Add Account…` (or a `meatbox://pair` URL) to open the pairing sheet.
- From setup, choose `Use server on another host…` to open `Server on another host` and inspect discovered servers or enter a pairing link and server address, proceed to `Device approval` when approving a host, press `Escape` to move back between setup browsing screens, or click the header's `Inbox` button to leave setup.
- From the pairing sheet, click `Cancel` (or press `Escape` to collapse) to leave pairing.

## Driving it with bombadil-mac.sh and meatbox

Preconditions:

- Use a dedicated disposable macOS test account on `<test-host>` with an unlocked Aqua session.
- Confirm no `Meatbox` process, `meatbox serve` process, or port `7420` listener is running (`scripts/bombadil-mac.sh --doctor`).

- **Campaign.** **First-run local bootstrap.** On a clean disposable account (no `~/.meatbox` and no `accounts` key in `com.meatbox.mac`), run `scripts/bombadil-mac.sh --disposable-account --duration 2m --run-limit 60s --out <output-dir>`. Confirm bootstrap succeeds (`~/.meatbox/active` and `~/.meatbox/server` created, `defaults read com.meatbox.mac accounts` populated, four open synthetic requests seeded into project `local` before fuzzing), the fuzz pass exits `0` with `Violations: 0`, and zero survivors remain on port `7420`. A ticket that changes first-run bootstrap launches `Meatbox.app` once on a clean disposable account instead.
- **Campaign.** **Automated setup navigation.** Inspect the numbered healthy traces with `bombadil trace --json <output-dir>/meatbox-mac-0.bin`. Require `setup=yes` for Settings → Configure Server… → server chooser → Use server on another host… → Server on another host → Back → chooser → Inbox. The harness leaves addresses, pairing controls, discovered servers and installation buttons alone.
- **Server chooser and pairing sheet.** On a paired disposable account, open `Settings → Account → Configure Server…` to enter the server chooser and choose `Use server on another host…`, or open `Settings → Account → Add Account…`. Ordinary paired launches do not start Bonjour `_meatbox._tcp` browsing; browsing starts when the server chooser, `Server on another host`, `Device approval`, or the pairing sheet is visible. Moving between setup browsing screens (`Escape` from `Device approval` back to `Server on another host`, or from `Server on another host` back to the server chooser) does not stop browsing. Leaving setup via the header's `Inbox` button or leaving pairing via `Cancel` navigates to `Inbox`, pressing `Escape` from pairing collapses the panel, and each exit stops browsing cleanly. Settings closes when setup or pairing opens. `No other servers found.` is a valid result when no other eligible server is advertising on the network. Setup and the pairing sheet stay open and keep typed values when another app is clicked. A code or link entered in setup joins without a second Connect screen; discovered servers offer "Use code", and Approve offers "Use a pairing code instead".
- **Verify Bonjour browsing lifecycle in unified logs.** Run these blocks in one shell session so `APP`, `START`, and `PAIR_START` persist. On a previously paired disposable account, record a fresh start timestamp, launch `Meatbox.app` normally, and wait for its local server:

  ```sh
  APP="<path-to-Meatbox.app>"
  START="$(date '+%Y-%m-%d %H:%M:%S')"
  open -a "$APP"
  curl -fsS --retry 30 --retry-delay 1 --retry-connrefused http://127.0.0.1:7420/health
  ```

  Press `Cmd+N` and confirm the paired Inbox is visible. Confirm ordinary paired launch produces zero `_meatbox._tcp` entries. This command exits `0` only when `log show` succeeds and finds no match:

  ```sh
  LOG="$(/usr/bin/log show --start "$START" --info --debug \
    --predicate 'process == "Meatbox" AND subsystem == "com.apple.network"')" &&
    ! printf '%s\n' "$LOG" | grep -E '_meatbox\._tcp|nw_browser'
  ```

  While `Meatbox.app` stays running, record a fresh timestamp and open the pairing sheet via URL:

  ```sh
  PAIR_START="$(date '+%Y-%m-%d %H:%M:%S')"
  open -a "$APP" 'meatbox://pair?offer=test'
  ```

  Query from `PAIR_START`. This command exits `0` only when `log show` succeeds and finds a match:

  ```sh
  LOG="$(/usr/bin/log show --start "$PAIR_START" --info --debug \
    --predicate 'process == "Meatbox" AND subsystem == "com.apple.network"')" &&
    printf '%s\n' "$LOG" | grep -E '_meatbox\._tcp|nw_browser'
  ```

  Confirm a `_meatbox._tcp` browser is created with a browser identifier. Leave pairing (`Cancel` or `Escape`) while `Meatbox.app` stays running, re-run the `PAIR_START` query, and confirm the same browser identifier transitions to cancelled before quitting `Meatbox.app`.
- **CLI pairing offer round-trip (isolated temp server).** Follow `fixtures/synthetic/walkthrough/README.md` with a private temp `MEATBOX_STATE_DIR` and unused loopback port (such as `127.0.0.1:17420`) to verify `meatbox pair create`, `meatbox pair inspect`, and `meatbox join` end to end without touching `~/.meatbox`.

## Gotchas

- Ordinary paired launches do not start Bonjour `_meatbox._tcp` browsing; browsing starts only when the server chooser, `Server on another host`, `Device approval`, or the pairing sheet (`Add Account…` or `meatbox://pair`) is visible, including when a paired user enters setup via `Configure Server…`. On a fresh signed account, entering discovery can trigger the macOS Local Network prompt, which causes `noUnexpectedSystemAlerts` to fail if triggered during a fuzz pass. `--doctor` fails while the prompt remains on screen, so answer it on `<test-host>` before the next run.
- Keep browsing proof, discovery-list proof, and signed permission proof separate: unified logs prove `_meatbox._tcp` browser creation and cancellation, `No other servers found.` is valid when no other eligible server is advertising on the network, and an unsigned run does not prove signed-build Local Network prompt behavior.
- Never pass real pairing offers or tokens as CLI arguments on a shared host (`ps` exposes command-line arguments). Use only synthetic loopback test instances on a single-user test host.
- Running the healthy-server fuzz campaign resets `localServiceStopped` to `false` and uses the existing disposable account if already bootstrapped; to re-test first-run bootstrap, clear the defaults of the installed app's own `CFBundleIdentifier` (published builds do not use `com.meatbox.mac`), `~/.meatbox`, and `~/Library/Application Support/Meatbox` only on the disposable test account. Before you open a signed build, follow [Signed builds](../SKILL.md#signed-builds).
- Unsigned builds cannot test APNs push prompts or signed `SMAppService` Login Item registration; verify those separately on signed devices.
