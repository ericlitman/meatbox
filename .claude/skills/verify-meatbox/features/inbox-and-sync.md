# Inbox and sync

Inbox displays pending decisions from the connected Meatbox server, supports live search and section/project filtering, opens decision cards for inspection, refreshes on demand, and surfaces actionable sync failures when the server is unavailable or outdated.

## Sub-features

- `inbox-open` opens the Inbox surface from collapsed or Settings states.
- `inbox-search` filters visible rows by query text, displays `No matches` for unmatched queries, and restores rows when cleared.
- `inbox-filters` opens the `Filters` menu and narrows or resets section and project scope.
- `inbox-decision-card` opens a decision card, shows normalized choice labels without repeated effects, renders a concise summary lead with `Background` already open on every card and an HTML brief preview (`Design preview`, `Details` info menu, `Expand`/`Done`) or literal HTML source (`--html-source`), scrolls content, and returns to Inbox with `Escape` without submitting.
- `inbox-submit` sends `Record cobalt` on the disposable card, opens the next counted open card matching the active filter first and then unfiltered `To answer` order, and closes the attached notch when none remain while connected. Offline or detached surfaces return to Inbox. Reopen its receipt from Answered (before or after acknowledgment). Correcting an answer stays on its receipt.
- `inbox-refresh` triggers a manual sync with `Cmd+R` without producing `"Couldn’t load inbox"` or `"Server update required"`.
- `inbox-stale-server-404` shows `"Server update required"`, `"Update your Meatbox server, then try again. If it’s already current, check the server address."`, and `Try Again` (with zero `"Couldn’t load inbox"` or raw error text) when `POST /v1/identity` returns HTTP 404 for a previously paired loopback account, and repeats `POST /v1/identity` when `Try Again` is pressed while the app stays responsive.

## How to get to it (user POV)

- Press `Cmd+N` or choose `File → Open Inbox` in the main menu.
- Click the notch indicator (`Open Meatbox`) or press the configured global shortcut (`⌥⌘I` or `⌥⌘M`). The shortcut opens the card shown on the notch preview, returns from a card to Inbox, and closes Meatbox from Inbox.
- Inside Inbox, press `Cmd+F` or click `Search` to focus the search field, click `Filters` to open section/project filters, press `Cmd+R` to refresh, or click a row / press `Return` to open a decision card and `Escape` to return.
- Inside a decision card, press `1` to `9` or the up and down arrows to choose an option. Press `Tab` and `Shift+Tab` to move between the options, Note, Attach files and Send. Press `Return` to send, or `Cmd+Return` while Note has focus. `Return` adds a line in every multi-line reply field. `Send` shows the key that works. Return never authorizes a permission card.
- Press `Shift+Cmd+[` and `Shift+Cmd+]`, or the up and down arrows in the card header, to open the previous and next open card.
- Inside a decision card, read the full formatted summary under `Background`, which starts open on every card, open the `Details` info menu on an attachment heading to inspect its filename, or press `Expand` to open the enlarged preview sheet and `Done` to close it.

## Driving it with bombadil-mac.sh and meatbox

Preconditions:

- `scripts/bombadil-mac.sh --doctor` passes on a disposable macOS test account.
- No existing `Meatbox` app, `meatbox serve`, or port `7420` listener is running.
- `fixtures/synthetic/walkthrough/manifest.json` is present in the checkout.

- **Campaign.** Run `scripts/bombadil-mac.sh --disposable-account --duration 2m --run-limit 60s --out <output-dir>`. Require exit `0`, `Violations: 0` and all coverage flags set to `yes`.
- **Campaign.** Inspect each numbered trace with `bombadil trace --json <output-dir>/meatbox-mac-0.bin`. Check for nonempty search input via `SetValue`, opening the Filters menu and a seeded row press that opens its reader.
- **Campaign.** On “Inspect the synthetic layout proof?”, confirm `Background` starts open and shows `BMB-BG-42` and the image has the description “Bombadil evidence image with three blue bars”. For `html_brief=yes`, verify that the reader shows the synthetic inline preview (`screen=evidence`, `inlineWeb=true`) before `Expand` opens the sheet. Scrolling the inline preview or sheet must change the web heading positions or visibility. `Done` must restore the reader.
- **Campaign.** On “Record the disposable Bombadil answer? [bmb-…]” with the tag in `seed-disposable.json`, confirm `Record cobalt` precedes enabled `Send`. Check that `Send` opens the next counted open card matching the active filter first and then unfiltered `To answer` order. When none remain, the connected attached notch closes, while offline or detached surfaces return to Inbox. Then check the row with the same tag opening “Your answer” with “Record cobalt”. Match `seed-ids.json` to `post-run-readback.json` for the cobalt outcome and three open requests.
- **Campaign.** Run `bombadil trace --json <output-dir>/meatbox-mac-recovery.bin`. Confirm the update banner, exact recovery sentence and applied `Try Again` followed by a responsive state. In `recovery-stub.jsonl`, find an unauthenticated identity POST returning 404 between the two state timestamps. Trace timestamps use microseconds and the stub uses milliseconds. Exclude the 15-second background refresh and require zero requests to `/v1/sync` and `/v1/sync/snapshot`.
- **Stale-server recovery by hand.** Leave a request open so the notch stays visible. Quit `Meatbox.app`, then run this server, which logs each request and answers 404:

  ```sh
  python3 -c 'from http.server import *; H = BaseHTTPRequestHandler; H.do_GET = H.do_POST = lambda s: s.send_error(404); HTTPServer(("127.0.0.1", 7420), H).serve_forever()'
  ```

  Launch `Meatbox.app` normally, open Inbox and press `Try Again`. Check the result in `inbox-stale-server-404` and find a new `POST /v1/identity` in the server log. Quit the app, stop the server, launch again and confirm Inbox loads.
- **Verify HTML brief, formatted summary, and `--html-source` decision cards (synthetic CLI submissions).** With the disposable account's local server running and `MEATBOX_TOKEN`, `MEATBOX_URL`, and `MEATBOX_STATE_DIR` unset, create a synthetic HTML file named `ui-brief-a12b34.html` in a scratch directory outside the repo and submit a request with a multi-sentence summary beginning `Review the design.`:

  ```sh
  BRIEF="<scratch-dir>/ui-brief-a12b34.html"
  meatbox ask -p local \
    --question "Approve the synthetic design preview?" \
    --summary 'Review the design. Check **contrast**, *spacing*, and `ui-brief-a12b34.html` before approving.' \
    --choice a:approve \
    --choice b:reject \
    --attach "$BRIEF" \
    --harness standalone \
    --poll
  ```

  Open the card in `Meatbox.app`. Confirm it shows `Approve` and `Reject` without repeated effect lines, a concise visible lead with `Background` open and holding the full summary with `contrast` in bold, `spacing` in italics, and `ui-brief-a12b34.html` in monospace, `Design preview` as the attachment heading with `ui-brief-a12b34.html` accessible under the `Details` info menu, `Expand` opening the enlarged preview sheet and `Done` closing it, and reachable decision controls above `Background`. Custom attachment labels take precedence over generated labels, and a short viewport can hide the inline preview while keeping `Expand` available. Then submit a separate synthetic request with `--html-source` added and the same `--attach "$BRIEF"`, open it, and confirm it renders literal HTML source instead of a preview (`--html-source` conflicts with an explicitly supplied `webBrief`).

## Gotchas

- The healthy run rejects the update banner. The recovery run requires it and allows the `· Last synced …` suffix. Never use `Cmd+R` to simulate `Try Again`.
- The harness never submits the chart, checklist or layout proof. It reuses an open disposable card if a previous run stopped before submission.
- `MeatboxMac` auto-opens a single lightweight text-only request directly into review mode. Seeding two open requests (including the walkthrough chart manifest with an attachment) keeps the Inbox list view active for search and filter verification.
- Unset `MEATBOX_TOKEN`, `MEATBOX_URL`, and `MEATBOX_STATE_DIR` before invoking the helper CLI to seed against `~/.meatbox/active`, and confirm that account targets `http://127.0.0.1:7420`.
