# Verify Meatbox on iOS Simulator

Use a dedicated, booted iPhone simulator with Xcode 26 or later and an iOS 18 or later runtime.
Lease a slim simulator with Simlock. For a simulator you create yourself, run
`simslim on <udid>` before its first boot.

Install Python 3 and put these executables on `PATH`, or pass `--bombadil` and `--driver`.

- `bombadil 0.9.0` from `antithesishq/bombadil` at `9332fc4fdf07f5ad93e98d9ba52f81a9f0227b9a`
- `bombadil-ios` from `antithesishq/bombadil-drivers` at `b1470003cfb1a99acbc633831697434db3ffadd4`

Start a dedicated WebDriverAgent runner on that simulator. For a built runner, use

```sh
xcodebuild test-without-building -xctestrun <runner.xctestrun> \
  -destination "platform=iOS Simulator,id=$UDID" -parallel-testing-enabled NO
```

Check the runner's device and port before starting. WDA status alone cannot identify the simulator.
The default WDA URL is `http://127.0.0.1:8100`. Pass `--wda-url` for another endpoint.
The driver uses port 9100 on the same host for MJPEG unless you pass `--mjpeg-url`.

## Ticket check

Run the changed flow with `scripts/ui-check.py simulator`, as
[Ticket checks](./SKILL.md#ticket-checks) describes. Add a test method to
`Apps/MeatboxiOSUITests/Flows.swift` when no flow covers the change.

For how Inbox or a decision card looks, launch with canned data instead:

```sh
xcodebuild -project Apps/Meatbox.xcodeproj -scheme MeatboxiOS \
  -destination "platform=iOS Simulator,id=$UDID" -derivedDataPath DerivedData build
xcrun simctl install "$UDID" DerivedData/Build/Products/Debug-iphonesimulator/MeatboxiOS.app
xcrun simctl launch "$UDID" com.meatbox.ios \
  --demo-fixtures "$PWD/fixtures/synthetic/decision-cards/inbox.json"
```

Neither way needs Bombadil or WebDriverAgent. The fixture and live campaigns below are not ticket
checks.

## Doctor

Run from the repository root. Omit `--udid` only when exactly one iOS simulator is booted.

```sh
scripts/bombadil-ios.sh --doctor --udid "$UDID"
```

Doctor checks the tools, simulator, fixture JSON and adjacent `blobs/` without installing or
launching the app. WDA must report `sessionId: null` and `value.ready: true` before each run.

## Fixture campaign

```sh
scripts/bombadil-ios.sh --udid "$UDID" --duration 2m --run-limit 60s \
  --fixtures fixtures/synthetic/decision-cards/inbox.json --out <output-dir>
```

These are the default fixture and time limits. Use a new output directory or omit `--out`
for a unique temporary directory. Add `--profile` for driver timings.

The harness reuses an installed `com.meatbox.ios` or builds MeatboxiOS for the selected simulator.
Use `--bundle-id` to target another installed build. Pass `--build` to rebuild or `--app` to install
a prebuilt Simulator app and read its bundle ID. Either option can replace an existing build.

Each driver starts with a fresh copy of the fixture under the app's `tmp/` directory. Each copy
has its own preview cache. The campaign searches for `identifier`, resets search, selects and
clears To answer, opens and closes Settings, then opens “Keep this proof identifier?”.
It opens Request actions → Ask back, cancels the sheet, selects “Use a shorter name” and
checks the receipt after Send. Exploration uses search, swipes and navigation.

## Live campaign

Use a disposable account already paired on the simulator to `http://127.0.0.1:7420`. Include
an open choice request visible in the inbox with Ask back available. The service must report
Meatbox schema 1 and the same endpoint at `/health`. The first saved account must match.

```sh
scripts/bombadil-ios.sh --doctor --udid "$UDID" --live
scripts/bombadil-ios.sh --udid "$UDID" --live --out <output-dir>
```

Live mode checks a search with no matches and cancels Ask Back. It never selects or submits
an answer. Before fuzzing starts, live setup launches the app once, answers `Allow` to its iOS
notification permission prompt if undecided, and leaves notification permission granted on that
simulator. Any other system alert stops setup before fuzzing begins. Keep live traces private
because they contain the accessibility tree.

## Evidence and cleanup

Require exit 0, nonzero states, zero violations, rejected actions and fatal logs, and `yes` for
`inbox`, `search`, `filters`, `decision_card`, `ask_back` and `settings` in `summary.txt`.
Fixture runs also require `card_submission=yes`. Inspect each numbered trace separately.

```sh
bombadil trace <output-dir>/meatbox-ios-0.bin
bombadil trace --json <output-dir>/meatbox-ios-0.bin
```

Match each action to the preceding `controls` and `surface` snapshots and the resulting
`surface`. Wait steps may intervene. The five-second checks include WDA snapshot time.

The harness locks the selected UDID, restores Reduce Motion and keyboard preferences,
removes its staged fixtures and matching preview caches, and uninstalls only a fresh install.
It leaves traces, the simulator and WDA in place. When a timeout interrupts the driver,
the harness ends a WDA session only if the active app carries this campaign's unique launch
marker. A surviving session fails cleanup. Run doctor again before starting another campaign.
