# Inbox and sync

Inbox displays pending decisions from the connected Meatbox server, supports live search and section/project filtering, opens decision cards for inspection, refreshes on demand, and surfaces actionable sync failures when the server is unavailable or outdated.

## Sub-features

- `inbox-open` opens the Inbox surface from collapsed or Settings states.
- `inbox-search` filters visible rows by query text, displays `No matches` for unmatched queries, and restores rows when cleared.
- `inbox-filters` opens the `Filters` menu and narrows or resets section and project scope.
- `inbox-decision-card` opens a seeded decision card, scrolls its content, and returns to Inbox with `Escape` without submitting.
- `inbox-refresh` triggers a manual sync with `Cmd+R` without producing `"Couldn’t load inbox"`.
- `inbox-stale-server-404` shows the `"Couldn’t load inbox"` failure banner with `"Try again in a moment."` and `Try Again` when `POST /v1/identity` returns HTTP 404, and the app stays responsive.

## How to get to it (user POV)

- Press `Cmd+N` or choose `File → Open Inbox` in the main menu.
- Click the notch indicator (`Open Meatbox`) or press the configured global shortcut (`⌥⌘I` or `⌥⌘M`).
- Inside Inbox, press `Cmd+F` or click `Search` to focus the search field, click `Filters` to open section/project filters, press `Cmd+R` to refresh, or click a row / press `Return` to open a decision card and `Escape` to return.

## Driving it with bombadil-mac.sh and meatbox

Preconditions:

- `scripts/bombadil-mac.sh --doctor` passes on a disposable macOS test account.
- No existing `Meatbox` app, `meatbox serve`, or port `7420` listener is running.
- `fixtures/synthetic/walkthrough/manifest.json` is present in the checkout.

- **Healthy seeded Inbox fuzz pass.** Run `scripts/bombadil-mac.sh --disposable-account --duration 2m --run-limit 20s --out <output-dir>` (adding `--gui-wrapper <path>` over SSH). Exit code is `0`, `summary.txt` reports `Violations: 0`, and `Coverage:` reports `inbox=yes`, `search=yes`, `filters=yes`, and `decision_card=yes`.
- **Verify search and filter coverage in traces.** Run `bombadil trace --json <output-dir>/meatbox-mac-0.bin` and inspect states with `SetValue` actions (`""`, `"bars"`, `"chart"`, `"review"`, `"zzzz-no-match"`) and `AXMenuItem` presses inside `Filters`. Each state has `running: true`, `responsive: true`, `violations: []`, and zero `"Couldn’t load inbox"` text in `windows`.
- **Verify decision card open and scroll.** In the trace output, confirm a state showing seeded choice labels (`Add labels` / `Keep the chart` or `Looks ready` / `Hold for edits`) followed by `{ Scroll: { path, deltaY } }` and `Escape` returning to Inbox while both seeded cards remain open.
- **Verify stale-server HTTP 404 failure banner (separate check).** Stop any local service so port `7420` is free. Start a temporary loopback HTTP stub on `127.0.0.1:7420` that returns HTTP 200 `{"app":"Meatbox","schemaVersion":1,"endpoint":"http://127.0.0.1:7420"}` on `GET /health` and HTTP 404 on `POST /v1/identity`:

  ```sh
  python3 -c '
  from http.server import BaseHTTPRequestHandler, HTTPServer
  class H(BaseHTTPRequestHandler):
      def do_GET(self):
          if self.path == "/health":
              body = b"{\"app\":\"Meatbox\",\"schemaVersion\":1,\"endpoint\":\"http://127.0.0.1:7420\"}"
              self.send_response(200); self.send_header("Content-Type", "application/json")
              self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
          else:
              self.send_response(404); self.end_headers()
      def do_POST(self):
          self.send_response(404); self.end_headers()
  HTTPServer(("127.0.0.1", 7420), H).serve_forever()
  '
  ```

  Launch the disposable-account `Meatbox.app` against that stub, open Inbox (`Cmd+N`), and press `Cmd+R`. Confirm Inbox shows `"Couldn’t load inbox"`, `"Try again in a moment."`, and `Try Again`, that pressing `Try Again` keeps the app responsive and shows the banner again, then stop `Meatbox.app` and the stub server and confirm port `7420` is free.

## Gotchas

- `scripts/bombadil/meatbox-mac.spec.ts` asserts `noInboxLoadError` for healthy servers; do not run the healthy-server spec against the HTTP 404 stub expecting a pass.
- `main` has no dedicated server-upgrade copy for HTTP 404. Update this recipe when that copy lands.
- Submitting an answer (`Send` / `Cmd+Return`) removes the card from the open queue. The fuzz spec blocks submission controls so seeded cards stay available across runs.
- `MeatboxMac` auto-opens a single lightweight text-only request directly into review mode. Seeding two open requests (including the walkthrough chart manifest with an attachment) keeps the Inbox list view active for search and filter verification.
- Unset `MEATBOX_TOKEN`, `MEATBOX_URL`, and `MEATBOX_STATE_DIR` before invoking the helper CLI to seed against `~/.meatbox/active`, and confirm that account targets `http://127.0.0.1:7420`.
