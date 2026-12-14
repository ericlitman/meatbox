# Meatbox

Meatbox has native macOS and iOS apps and a Rust command-line tool. Each app shows the
schema version and default endpoint. The CLI checks server configuration without opening a socket.

## Clone

Set `REPO_URL` to the clone URL from GitHub.

```sh
git clone "$REPO_URL" meatbox
cd meatbox
```

## Check the Rust workspace

Install [rustup](https://rustup.rs/). The workspace selects Rust 1.90.0.

```sh
cargo run -p meatbox-cli -- --version
cargo run -p meatbox-cli -- serve --check
cargo test --workspace
```

Expect `Meatbox schema 1 at http://127.0.0.1:7420`. To check a different address,
append `--bind 127.0.0.1:8080` to `serve --check`. Use a numeric IP and a port from 1 to 65535.

## Run on Mac

Use Xcode 16 or later with Swift 6.0 or later on macOS 15 or later.

```sh
swift test
xcodebuild -project Apps/Meatbox.xcodeproj -scheme MeatboxMac \
  -destination 'platform=macOS' -derivedDataPath DerivedData build
open DerivedData/Build/Products/Debug/MeatboxMac.app
```

## Run on an iPhone simulator

Install an iOS 18 or later simulator runtime in Xcode. Choose an available iPhone from the list.
Set `UDID` to its identifier. Skip the boot command if the iPhone is running.

```sh
xcodebuild -project Apps/Meatbox.xcodeproj -scheme MeatboxiOS \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath DerivedData build
xcrun simctl list devices available
UDID="your-simulator-identifier"
xcrun simctl boot "$UDID"
open -a Simulator --args -CurrentDeviceUDID "$UDID"
xcrun simctl install "$UDID" DerivedData/Build/Products/Debug-iphonesimulator/MeatboxiOS.app
xcrun simctl launch "$UDID" com.meatbox.ios
```

## Local signing

The default Mac and simulator builds need no development team. For a signed build, copy
`Apps/Config/LocalSigning.xcconfig.example` to `Apps/Config/LocalSigning.xcconfig` and replace
the two placeholders with your team and bundle prefix. Select the target device in Xcode.
Use your new prefix in place of `com.meatbox` when launching with `simctl`.
Keep local signing settings out of Git.
