# Settings and local service

Settings lets the user configure notch and shortcut preferences, inspect the connected account, check the embedded local service status and connection details, and confirm the managed `meatbox serve` helper shuts down cleanly when `MeatboxMac` exits.

## Sub-features

- `settings-open` opens the `Settings` window from the attached Inbox, app menu or shortcut.
- `t3-linked-hosts` lists each T3 Code host that needs attention or is being set up, with one status and at most one button. `Sync hosts`, opening Settings and returning to the app each start a sync.
- `local-service-health` confirms `http://127.0.0.1:7420/health` responds with schema `1` and the expected endpoint while `MeatboxMac` is running.
- `local-service-connection-details` expands `Advanced → Local Service → Connection details` and shows `Connected`, server name, schema, and endpoint.
- `local-service-clean-teardown` terminates the foreground managed `meatbox serve --managed --exit-on-stdin-eof` helper when `MeatboxMac` quits, leaving zero orphaned processes and port `7420` free.

## How to get to it (user POV)

- Press `Cmd+,` or choose `Meatbox → Settings…` in the main menu.
- Click the `Settings` gear in the attached Inbox header.
- Inside `Settings`, expand `Advanced → Local Service` and `Connection details`.

## Driving it with bombadil-mac.sh and meatbox

Preconditions:

- `scripts/bombadil-mac.sh --doctor` passes on a disposable macOS test account.
- Unsigned `Meatbox.app` embeds both `Contents/Helpers/meatbox` and `Contents/Helpers/MeatboxHelper.app/Contents/MacOS/meatbox`.

- **Verify embedded helper binary.** Run `<app>/Contents/Helpers/meatbox --help` and `<app>/Contents/Helpers/meatbox serve --check --bind invalid`. `--help` exits `0` and prints CLI usage; `serve --check --bind invalid` exits `2`.
- **Campaign.** **Exercise Settings under Bombadil.** Run `scripts/bombadil-mac.sh --disposable-account --duration 2m --run-limit 60s --out <output-dir>`. Confirm exit code `0`, `Violations: 0`, `settings=yes` and `setup=yes` in `<output-dir>/summary.txt`.
- **Check linked hosts.** Run `scripts/ui-check.py mac linked-hosts --app <folder> --host <test-host>`. It uses `cloudflared` on the test host, or Tailscale HTTPS when that is missing. A fake T3 Code serves the hosts. Restricted and expired hosts show `Open T3 Code`, an unreachable host shows `Offline` with no button, and `Publisher setup incomplete` shows `Copy setup command`. The run enrolls hosts over HTTPS, approves one on the Mac, and saves screenshots and one request log per stage.
- **Verify local `/health` and Connection details live.** Launch the unsigned `Meatbox.app` on the disposable account, open Settings (`Cmd+,`), expand `Advanced → Local Service → Connection details`, and run `curl -fsS http://127.0.0.1:7420/health`. HTTP output is JSON with `"app":"Meatbox"`, `"schemaVersion":1`, and `"endpoint":"http://127.0.0.1:7420"`, and Settings displays `Connected`, schema `1`, and `http://127.0.0.1:7420`.
- **Verify clean helper teardown.** Quit `Meatbox.app` (or let `scripts/bombadil-mac.sh` finish its runs) and run `lsof -w -nP -iTCP:7420 -sTCP:LISTEN` plus `scripts/bombadil-mac.sh --doctor`. Zero `Meatbox` or `meatbox serve` processes remain and port `7420` is free.

## Gotchas

- Unsigned builds run the embedded local service as a foreground child (`meatbox serve --managed --exit-on-stdin-eof`) rather than a registered `SMAppService` LaunchAgent. That foreground child must exit automatically when `MeatboxMac` closes stdin on termination; a surviving listener on port `7420` is a real bug.
- If `localServiceStopped` was previously set to `true` in `com.meatbox.mac` defaults, `MeatboxMac` will not auto-start the local service at launch. `scripts/bombadil-mac.sh` resets `localServiceStopped` to `false` on the disposable account before bootstrapping.
- Before the first healthy run and after the last one, seeding and readback may use a temporary managed helper. Each healthy app launch owns its own helper. Only after readback releases port `7420` does the recovery stub take over.
- In Settings the harness allows disclosure triangles, `Refresh`, `Preview on hover` and
  `Configure Server…` (`Continue setup` before an account exists). It never adds an account
  or device. `Show at top of screen` persists a collapsed-notch visibility preference. Check `Stop`, `Remove from This Mac…`,
  `Set up Tailscale HTTPS` and `Use HTTPS` by hand on the disposable account because they
  change the host. `Decision notifications` shows the current status.
