# Signing and packaging

Use Xcode 16 or later for the Mac app and Xcode 26 or later for the iPhone app. The apps run on
macOS 15 and iOS 18 or later. Run builds from the repository root. Each distributor supplies their
own Apple team, app identifiers, certificates and provisioning profiles.

## Builds without a team

Leave `Apps/Config/LocalSigning.xcconfig` absent for CI. The
[base settings](../Apps/Config/Base.xcconfig) default to local signing on Mac and disable
device signing. To check compilation without signing either app, run these commands.

```sh
xcodebuild -project Apps/Meatbox.xcodeproj -scheme MeatboxMac \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Apps/Meatbox.xcodeproj -scheme MeatboxiOS \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

The `MeatboxMac` scheme builds `Meatbox.app`. Build the [service helper](self-hosting.md)
before the Mac build to include it at `Contents/Helpers/meatbox`. A build from source carries no
release checksums, so it does not install or update Meatbox on other machines.

Use the [local run instructions](../README.md#run-on-mac) to launch the apps. A simulator
build cannot be installed on an iPhone.

## Sign for your own devices

Add your Apple account to Xcode. Make this copy once and edit only the ignored file.

```sh
cp Apps/Config/LocalSigning.xcconfig.example Apps/Config/LocalSigning.xcconfig
```

Replace `YOUR_TEAM_ID` in `DEVELOPMENT_TEAM` and change `MEATBOX_BUNDLE_PREFIX` from
`com.example.meatbox` to a unique prefix you control. The targets append `.mac`, `.ios`,
`.ios.widgets` and `.ios.notification-service`. Register the identifiers with your team.
The example enables automatic Apple Development signing and allows signing on iPhone.
Select your Mac or a registered iPhone as the destination in Xcode.

Register `group.com.example.meatbox.ios` with your prefix. Enable that App Group and
Keychain Sharing for the iOS app and notification service. Both use the same
`$(AppIdentifierPrefix)com.meatbox.enrollment` access group. Keep these settings for
signed builds with or without push.

```xcconfig
MEATBOX_IOS_APP_GROUP = group.$(MEATBOX_BUNDLE_PREFIX).ios
MEATBOX_IOS_NOTIFICATION_SERVICE_ENTITLEMENTS = MeatboxNotificationService/MeatboxNotificationServiceSigned.entitlements
```

On first launch the app moves the account list and inbox files into the group. The
extension can read them after the first device unlock. A build that declares the group
stops at a storage error if it cannot use it. Unsigned builds keep Application Support.

To use `*Push.entitlements`, enable Push Notifications and Associated Domains on both app
IDs and refresh their profiles. Keep these settings from the example.

```xcconfig
MEATBOX_MAC_ENTITLEMENTS = MeatboxMac/MeatboxMacPush.entitlements
MEATBOX_IOS_ENTITLEMENTS = MeatboxiOS/MeatboxiOSPush.entitlements
```

By default the files request the development environment with `com.apple.developer.aps-environment`
on macOS and `aps-environment` on iOS. Check the signed entitlements after export. The
provisioning profile and distribution method determine which environment the build can use.

For signed builds without push, replace those two lines in the local file. These files keep
the shared Keychain group that carries owner enrollment between your devices.

```xcconfig
MEATBOX_MAC_ENTITLEMENTS = MeatboxMac/MeatboxMacSigned.entitlements
MEATBOX_IOS_ENTITLEMENTS = MeatboxiOS/MeatboxiOSSigned.entitlements
```

## Configure APNs

Create an APNs signing key in your Apple developer account. Store the downloaded P-256
PKCS#8 PEM key outside the repository, app bundles and web root. The service must be able
to read the regular file. Set its owner to the service user and its mode to exactly 0600.
Protect the parent directory and keep a separate encrypted backup of the key.

Supply these five environment variables to the **server process** through its supervisor.

| Variable | Value |
| --- | --- |
| `MEATBOX_APNS_KEY_PATH` | Absolute path to the private `.p8` file |
| `MEATBOX_APNS_TEAM_ID` | Apple team ID for the key |
| `MEATBOX_APNS_KEY_ID` | Apple key ID |
| `MEATBOX_APNS_IOS_TOPIC` | Signed iOS app ID, e.g. `com.example.meatbox.ios` |
| `MEATBOX_APNS_MAC_TOPIC` | Signed Mac app ID, e.g. `com.example.meatbox.mac` |

Use the exact bundle identifiers for the topics. Restart the service. If the key path is
unset, Meatbox disables APNs. If set, the provider requires all four other values, including
both topics. Allow outbound HTTPS with HTTP/2 to Apple's sandbox and production APNs hosts.
Pair the signed app. Allow alerts when prompted and send a new request to each device.
With previews visible, check the project name, question and short summary in the alert.
Check **Settings → Notifications** for the delivery state. If the OS blocks alerts, allow
them in system settings. An unsigned build or disabled provider still supports foreground refresh.

To inspect the latest APNs result, run this read-only query in the server state directory.
It excludes device tokens (`token_hex`). Check the result before changing the registration.

```sh
sqlite3 -readonly meatbox.sqlite3 'SELECT platform, environment, push_enabled,
  last_apns_status, last_apns_reason, last_apns_accepted_at FROM push_registrations;'
```

A status of 200 means Apple accepted the alert. A zero means no HTTP response arrived.
The reason is empty when Apple accepts the alert or supplies no readable reason.

## iPhone alerts through iCloud

Without an APNs key on the server, the Mac app can send alerts through the user's own private
iCloud database. The iPhone needs no connection to the server. Both devices must use the same
Apple Account, and the Mac app must be running. The Mac app sends alerts for the account that it
has open, and the iPhone shows them even if it has no account or a different one.

Create an iCloud container and enable iCloud with CloudKit for `.mac`, `.ios` and
`.ios.notification-service`. Refresh their profiles. Set these values.

```xcconfig
MEATBOX_ICLOUD_CONTAINER = iCloud.com.example.meatbox
MEATBOX_MAC_ENTITLEMENTS = MeatboxMac/MeatboxMacPushCloud.entitlements
MEATBOX_IOS_ENTITLEMENTS = MeatboxiOS/MeatboxiOSPushCloud.entitlements
MEATBOX_IOS_NOTIFICATION_SERVICE_ENTITLEMENTS = MeatboxNotificationService/MeatboxNotificationServiceSignedCloud.entitlements
```

A development build creates the record types on first use. Deploy the schema to Production in
CloudKit Console before you distribute a build. In GitHub Actions, set the repository variable
`MEATBOX_ICLOUD_CONTAINER`, and the workflows select these files and the Production environment.
With the container empty, the apps do not use CloudKit.

## Read and answer through iCloud

An iPhone that is not paired with a server uses the same container to read the inbox and send
answers, permission decisions included. No extra setting is needed. The iPhone creates the `Inbox`
zone in the private database. While that zone exists, the running Mac app checks it every two
seconds, copies the account that it has open into it, and submits waiting answers to the server. A
paired iPhone uses its direct connection only.

The zone holds two record types. No query index is needed.

| Record | Name | Fields |
| --- | --- | --- |
| `Inbox` | SHA-256 of the account ID | `cursor` and `configVersion` (Int64), `copy` (Asset) |
| `Answer` | `ans-` and the SHA-256 of the idempotency key | `account` (String), `submission` and `reply` (encrypted Bytes) |

CloudKit Production does not create record types. Before you distribute a build, run a development
build, answer one question from an unpaired iPhone and let the Mac app deliver it, so that every
field exists. Then deploy the schema to Production in CloudKit Console, and answer one question on
a Production build.

Attached images, briefs, media and reply files need a paired iPhone. If the server has its own APNs
key, the Mac app sends no iCloud alerts, so an iPhone that uses only iCloud gets none.

## T3 delivery on Mac

Enable Keychain Sharing for the signed Mac target. Select `MeatboxMacSigned.entitlements`
or the push variant. The Mac app and its bundled service helper
(`Contents/Helpers/MeatboxHelper.app`) share the device-only, nonsynchronizing
`$(AppIdentifierPrefix)com.meatbox.t3-delivery` group, while `Contents/Helpers/meatbox` stays
plain-signed for standalone CLI installation. The helper bundle receives only that group and
carries the app's embedded provisioning profile. Inspect both signatures with
`codesign -d --entitlements :-` after export. Verify the group prefix matches and the helper
lacks `com.meatbox.enrollment`. Reauthorize T3 to create a grant generation for an older
installation. For an installed signed build, quit the GUI and verify an outbound wake through
the managed service.

The helper bundle has its own bundle ID, the app ID plus `.helper`, so LaunchServices and
Notification Center resolve the app's ID only to `Meatbox.app`, while it keeps the app's
`com.apple.application-identifier` for its provisioning profile and Keychain group. That
identifier lets it read every item in the app-ID Keychain group, so the GUI keeps owner
tokens, pending-owner tokens, remote claim keys and T3 OAuth tokens in the device-only,
nonsynchronizing `$(AppIdentifierPrefix)com.meatbox.enrollment` group, listed first in the
signed entitlements. At launch, and again before it starts or registers the helper, the app
moves every such item from the app-ID group or the legacy file keychain into that group and
deletes the old copy. If that move fails, the helper does not start. Reads, writes and
removals also move or delete any old copy, and fail instead of reporting a missing or removed
item when the keychain refuses.

A signed build fails if the app lacks `embedded.provisionprofile`, `AppIdentifierPrefix` or
`DEVELOPMENT_TEAM`, instead of signing a helper that cannot read the T3 delivery group. The
helper copies its version from the app's built `Info.plist`. On upgrades, LaunchServices can
keep records of older helper copies registered under the app's ID (for example, old
`DerivedData` builds) until
`/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u <path to that MeatboxHelper.app>`
removes them.

An unsigned or ad-hoc build can run the foreground service. Without shared Keychain access,
the app cannot hand its T3 grant to the service, so run
[`meatbox setup t3`](self-hosting.md#connect-the-server-to-t3-code) on the server host. Meatbox never saves the T3
OAuth grant in a development token file. Keep unsigned builds free of provisioning profiles.

## GitHub Actions distribution

Set repository variables `APPLE_TEAM_ID` and `MEATBOX_BUNDLE_PREFIX` (for example,
`com.example.meatbox`). Add the App Store Connect API key as repository secrets
`ASC_KEY_ID`, `ASC_ISSUER_ID` and `ASC_PRIVATE_KEY` (the complete PEM text).
Base64-encode each certificate with its private key as a PKCS#12 file and each profile
separately. Store passwords as plain secret values.

| Workflow | Additional repository secrets |
| --- | --- |
| [Mac DMG](../.github/workflows/release.yml) | `MAC_DEVELOPER_ID_P12_BASE64`, `MAC_DEVELOPER_ID_P12_PASSWORD`, `MAC_PROVISIONING_PROFILE_BASE64` |
| [TestFlight](../.github/workflows/testflight.yml) | `IOS_DISTRIBUTION_P12_BASE64`, `IOS_DISTRIBUTION_P12_PASSWORD`, `IOS_APP_PROVISIONING_PROFILE_BASE64`, `IOS_WIDGETS_PROVISIONING_PROFILE_BASE64`, `IOS_NOTIFICATION_SERVICE_PROVISIONING_PROFILE_BASE64` |

Set `MAC_DMG_ENABLED` to `true` to require a signed, notarized and stapled universal
`Meatbox.dmg` alongside the CLI archives on every release. Otherwise releases stay CLI-only.
The workflow submits a ZIP of `Meatbox.app` for notarization, staples the ticket to the app
and verifies the app signature. It then builds, signs, notarizes and staples `Meatbox.dmg`.
Use a Developer ID Application certificate and a Developer ID profile for `.mac`.

Sparkle appcasts use the repository variable `SPARKLE_PUBLIC_ED_KEY` and the secret
`SPARKLE_PRIVATE_ED_KEY`. A self-distributor can generate and export a key pair with
Sparkle's `bin/generate_keys`, storing the private key as a secret and the public key as
the repository variable. The server must be upgraded before pushing a stable version tag,
because installed Mac apps update themselves soon after the release publishes.

A final `v*` tag builds, signs and uploads nothing until its commit has a passing status for all
five items of the [release checklist](release-checklist.md). Prerelease tags need no checklist.

TestFlight uploads run independently on stable version tags. Use an Apple Distribution
certificate and App Store Connect profiles for `.ios`, `.ios.widgets` and
`.ios.notification-service`. Enable production push and Associated Domains on both apps.
Leave both capabilities off the widget and notification service. Stable tags fail TestFlight
until the app and service profiles include the App Group and both profile secrets are set.
The archive uses `MEATBOX_IOS_NOTIFICATION_SERVICE_PROFILE` for the service profile name.

A tag such as `v1.2.3-beta.1` gives the Mac app version `1.2.3` and skips TestFlight.
Manual runs use the workspace version in `Cargo.toml`. To upload a prerelease, run
TestFlight manually and optionally set `marketing_version` to a value such as `1.2.3`. Manual
uploads set `testFlightInternalTestingOnly`, so builds for the Public Beta and the App Store must
come from a final tag.

## Archive and export

1. On the build Mac, run `cargo build --release -p meatbox-cli` with the default target
   directory. The Mac target copies `target/release/meatbox`, falls back to
   `target/debug/meatbox` and omits the helper if neither accepts `--exit-on-stdin-eof`.
   Build for the Macs you intend to support. For signed builds the copy phase expands
   `AppIdentifierPrefix` in `MeatboxHelper.entitlements` and signs the helper before Xcode
   signs the enclosing app.
2. In `Apps/Meatbox.xcodeproj`, choose **MeatboxMac** and a Mac destination. Use
   **Product → Archive**. In Organizer, choose **Distribute App** and export the signed
   `.app`. For direct distribution, use Developer ID, hardened runtime and notarization.
   Verify the exported app signature and the nested `Contents/Helpers/meatbox` signature.
3. Archive **MeatboxiOS** for a generic iOS device. In Organizer, export an `.ipa` for
   registered devices with matching app, widget and notification service profiles, or upload to App Store Connect
   for TestFlight. Install on a provisioned phone and check pairing.
4. Distribute only the intended exports. Inspect the packages for signing overrides, private
   keys, CLI profiles, databases, logs and uploads. Keep archives and signing assets private.
