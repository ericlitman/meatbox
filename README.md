# Meatbox

Send a decision from the CLI, review the evidence on macOS or iOS, and collect the answer
from the same conversation. A single `meatbox` binary runs the server and the CLI client.

- [Try a decision and restore it from backup](fixtures/synthetic/walkthrough/README.md)
- [Host the service on macOS or Linux](docs/self-hosting.md)
- [Build, sign and package the apps](docs/signing-and-packaging.md)
- [Upgrade, back up, move or retire an instance](docs/operations.md)

## Run a local instance

Install [rustup](https://rustup.rs/) and a native build toolchain. Run these commands from
the repository root. The workspace selects Rust 1.90.0.

```sh
cargo install --path crates/meatbox-cli --locked
meatbox serve
```

Leave the server running and check it from a second terminal.

```sh
curl -fsS http://127.0.0.1:7420/health
```

Expect `{"app":"Meatbox","endpoint":"http://127.0.0.1:7420","schemaVersion":1,"status":"ok"}`.
The Mac and iPhone simulator share this loopback address. Stop the server with
Control-C before starting the [walkthrough](fixtures/synthetic/walkthrough/README.md).
The walkthrough uses separate data and credentials.

## Decision contract

Read requests through `VersionedDecisionRequest`. Schema 1 supports choice, response, artifact,
permission, subset, rank, rate and buildCheck. A client may display a newer schema or an unknown
action. It must block writes until it understands the schema, every required feature and the
action. Only permission can authorize spending. An artifact is a read-only reference.

Pass the original JSON to Rust’s `validate_publish` and `validate_answer` before accepting a
write. Use `decode_write` for revision, correction, cancellation and receipt commands so misspelled
fields fail before the state transition. Swift’s `ContractCompatibility` checks answers locally.
The Rust validator makes the final decision.

A request keeps its identity across revisions. A stale base revision requires a reload. Keep
drafts private to the account, request and revision. Reuse notes, pins and scores only when both
the item ID and attachment digest match. A cancellation closes the request without an answer.
Answered, cancelled, expired, superseded and handledElsewhere are terminal. A correction to a
non-permission answer keeps the request answered and emits a new event naming the old event in
`supersedesEventId`.

Use one idempotency key per logical submission and one event ID per event. Reuse those IDs for
retries. Only the owner consumer in the event’s conversation can acknowledge its event ID.
Repeated acknowledgements from that owner have no further effect.

On macOS, `swift test --filter contractFixtures` runs the Rust example against the same
[synthetic cases](fixtures/synthetic/contract/v1/manifest.json) Swift decodes. To inspect the
write rejections for a newer action, run this command from the repository root.

```sh
cargo run -q -p meatbox-core --example contract_roundtrip -- 2026-06-10T12:00:00Z \
  < fixtures/synthetic/contract/v1/compatibility-future.json
```

## Run on Mac

Use Xcode 16 or later with Swift 6.0 or later on macOS 15 or later.

```sh
swift test
cargo build -p meatbox-cli
xcodebuild -project Apps/Meatbox.xcodeproj -scheme MeatboxMac \
  -destination 'platform=macOS' -derivedDataPath DerivedData build
open DerivedData/Build/Products/Debug/Meatbox.app
```

Click the mark below the camera or menu bar to open Meatbox. Use **Detach** to keep a
review in a resizable window. **Reattach** returns it to the panel.

The first launch opens **Connect your inbox**. Ask the owner for a
[fresh device invitation](docs/self-hosting.md). Paste the link or type the short code
and choose a server. Check the account and address before you choose **Connect**.
When you pair, Meatbox asks for notification permission if you haven’t decided yet.
Alerts show the project, decision and a short summary. Change permissions or hide previews
in **System Settings → Notifications → Meatbox**.
Open **Settings → Advanced → Local Service → Connection details** to check local health.

## Run on an iPhone simulator

Install an iOS 18 or later simulator runtime in Xcode. Choose an available iPhone from the list.
Set `UDID` to its identifier. Skip the boot command if the iPhone is running.

```sh
xcodebuild -project Apps/Meatbox.xcodeproj -scheme MeatboxiOS \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath DerivedData build
xcrun simctl list devices available
UDID="your-simulator-identifier"
xcrun simctl boot "$UDID"
xcrun simctl bootstatus "$UDID" -b
open -a Simulator --args -CurrentDeviceUDID "$UDID"
xcrun simctl install "$UDID" DerivedData/Build/Products/Debug-iphonesimulator/MeatboxiOS.app
xcrun simctl launch "$UDID" com.meatbox.ios
```

After pairing the simulator with the local server, open **Settings → Account → Connection
details** and use **Refresh** to check its status. On a physical iPhone, scan the QR code
from **Settings → Account → Show pairing QR code** on Mac or paste an invitation with a
[reachable HTTPS address](docs/self-hosting.md). If you change the signing
prefix, substitute your bundle ID for `com.meatbox.ios` in the launch command.
