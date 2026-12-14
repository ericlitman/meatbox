# Meatbox

Meatbox has native macOS and iOS apps and a Rust command-line tool. The CLI serves a local
instance, and each app shows that instance's health.

## Clone

Set `REPO_URL` to the clone URL from GitHub.

```sh
git clone "$REPO_URL" meatbox
cd meatbox
```

## Run a local instance

Install [rustup](https://rustup.rs/). The workspace selects Rust 1.90.0.

```sh
cargo test --workspace
cargo run -p meatbox-cli -- serve
```

Expect `Meatbox schema 1 at http://127.0.0.1:7420`. The server runs until you press Control-C.
Leave it running and check it from a second terminal:

```sh
curl http://127.0.0.1:7420/health
```

Expect `{"app":"Meatbox","schemaVersion":1,"endpoint":"http://127.0.0.1:7420"}`.
The apps connect to `http://127.0.0.1:7420`, so keep the default address while you run them.
To validate a different address without starting a server, run
`cargo run -p meatbox-cli -- serve --check --bind 127.0.0.1:8080`.
Use a numeric IP and a port from 1 to 65535.

## Run on Mac

Use Xcode 16 or later with Swift 6.0 or later on macOS 15 or later.

```sh
swift test
xcodebuild -project Apps/Meatbox.xcodeproj -scheme MeatboxMac \
  -destination 'platform=macOS' -derivedDataPath DerivedData build
open DerivedData/Build/Products/Debug/MeatboxMac.app
```

With the local instance running, the window shows `Meatbox`, `Schema 1`, the endpoint and
`Connected`. Stop the server and click Refresh to see `Unavailable`.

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

The simulator shares the Mac's loopback address, so the app reaches the same local instance
and shows the same health as the Mac app.

## Local signing

The default Mac and simulator builds need no development team. For a signed build, copy
`Apps/Config/LocalSigning.xcconfig.example` to `Apps/Config/LocalSigning.xcconfig` and replace
the two placeholders with your team and bundle prefix. Select the target device in Xcode.
Use your new prefix in place of `com.meatbox` when launching with `simctl`.
Keep local signing settings out of Git.
