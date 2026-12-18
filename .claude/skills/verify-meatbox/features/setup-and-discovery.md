# Setup and discovery

Setup initializes a local Meatbox server on first launch or connects to another server by pairing link or local network discovery, while keeping Bonjour discovery inactive during ordinary paired launches.

## Sub-features

- `setup-first-run-local` bootstraps a local server (`~/.meatbox/server`), writes `~/.meatbox/active`, and saves the local owner account when launched on a clean disposable account with no existing server.
- `setup-server-chooser` presents server selection (`Set up Meatbox` / `Choose your Meatbox server`) and `Use server on another host…` when entering setup.
- `setup-pairing-sheet` opens the pairing view from `Settings → Account → Add Account…` or a `meatbox://pair` URL and cancels back to Inbox with `Escape` or `Cancel`.
- `setup-local-network-gating` avoids Bonjour `_meatbox._tcp` browsing and Local Network prompts during already-paired launches, starting discovery only in unpaired setup or explicit server-discovery/pairing views.

## How to get to it (user POV)

- Launch `Meatbox.app` on an unpaired macOS account (no saved `accounts` in `com.meatbox.mac` defaults).
- From an already-paired account, open `Settings → Account → Continue setup` or `Add Account…`.
- From setup, choose `Use server on another host…` to inspect discovered servers or enter a pairing link and server address.

## Driving it with bombadil-mac.sh and meatbox

Preconditions:

- Use a dedicated disposable macOS test account on `<test-host>` with an unlocked Aqua session.
- Confirm no `Meatbox` process, `meatbox serve` process, or port `7420` listener is running (`scripts/bombadil-mac.sh --doctor`).

- **First-run local bootstrap.** On a clean disposable account (no `~/.meatbox` and no `accounts` key in `com.meatbox.mac`), run `scripts/bombadil-mac.sh --disposable-account --duration 2m --run-limit 20s --out <output-dir>`. Confirm bootstrap succeeds (`~/.meatbox/active` and `~/.meatbox/server` created, `defaults read com.meatbox.mac accounts` populated, two synthetic requests seeded into project `local`), the fuzz pass exits `0` with `Violations: 0`, and zero survivors remain on port `7420`.
- **Paired-launch Bonjour gating check.** On an already-paired disposable account, stream unified logs while launching `Meatbox.app` for 5 seconds and quitting cleanly:

  ```sh
  /usr/bin/log stream --style compact --predicate 'process == "Meatbox"' > <output-dir>/paired-launch.log &
  ```

  Confirm `<output-dir>/paired-launch.log` contains zero `_meatbox._tcp` browse entries and no Local Network permission alert appears (`systemAlerts` remains empty).
- **Explicit discovery and pairing check.** While streaming logs, open `Settings → Account → Continue setup` and choose `Use server on another host…`, or open `Add Account…`. Confirm the discovery/pairing view renders without crashing, and press `Escape` or `Cancel` to exit cleanly.
- **CLI pairing offer round-trip (isolated temp server).** Follow `fixtures/synthetic/walkthrough/README.md` with a private temp `MEATBOX_STATE_DIR` and unused loopback port (such as `127.0.0.1:17420`) to verify `meatbox pair create`, `meatbox pair inspect`, and `meatbox join` end to end without touching `~/.meatbox`.

## Gotchas

- Never pass real pairing offers or tokens as CLI arguments on a shared host (`ps` exposes command-line arguments). Use only synthetic loopback test instances on a single-user test host.
- Running the healthy-server fuzz campaign resets `localServiceStopped` to `false` and uses the existing disposable account if already bootstrapped; to re-test first-run bootstrap, clear the disposable account's `com.meatbox.mac` defaults, `~/.meatbox`, and `~/Library/Application Support/Meatbox` only on the disposable test account.
- Unsigned builds cannot test APNs push prompts or signed `SMAppService` Login Item registration; verify those separately on signed devices.
