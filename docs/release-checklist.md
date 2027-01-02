# Release checklist

Run these five items once per release, on the candidate's exact commit and its signed builds. Only
the Mac random smoke test uses an unsigned build of that commit. The release workflows refuse a
final `v*` tag until the commit has a finished result for each item.

| Item | Checks |
| --- | --- |
| [`iphone`](#real-iphone) | Pair, push, answer and receipt on a real iPhone |
| [`older-release`](#older-release) | The last release and the candidate work with each other |
| [`setup`](#setup-walk-through) | Update, first install, pairing and permissions on a Mac |
| [`mac-smoke`](#mac-random-smoke-test) | Two minutes of random use with no violations |
| [`what-changed`](#what-changed) | Merged work that no ticket check could cover on a real device |

Keep it to these five. An item that has found nothing for ten releases is a candidate for removal.

## Rules

- Use a throwaway server, a disposable Mac account and synthetic cards. Never use a real account.
- Before you open a signed app on the Mac, follow
  [Open a signed app](#open-a-signed-app) every time.
- Do not ask the owner for routine release work. Never pause a release to ask the owner to restart a
  host, waive an item, unblock a check or give another go-ahead. The agent that runs the release
  fixes real defects under [After a failure](#after-a-failure) and decides the rest. Ask the owner
  only for genuine owner decisions outside the authorized release scope, such as changing what ships
  or accepting a material risk; prior release authorization does not settle those choices.
- An already-authorized release stays authorized across interruptions, context compactions and
  status checks. When returning mid-release, recheck live evidence — the active candidate tag and
  commit, its `release/*` statuses and the release issue — to see what is recorded, already finished
  or still remaining, instead of trusting a stale handoff or an earlier candidate's results. If the
  owner asks for progress (for example, `catch up`), report the active candidate's current state,
  distinguishing its results from earlier candidates'. Unless the owner explicitly instructs you to
  pause or a genuine owner decision is pending, proceed with the remaining authorized checks and
  ship without asking for another go-ahead or waiting for a reply, whether or not the owner asked
  for status. Resuming keeps every other rule in this checklist — throwaway data,
  [Open a signed app](#open-a-signed-app), host-fault `skipped`, nonmaterial `fail-ship`,
  [After a failure](#after-a-failure) and [Refusal and recovery](#refusal-and-recovery) — in effect.
- When an item cannot run — including a host fault the agent cannot clear without the owner (for
  example, a minimal control app also shows no Accessibility windows on `<test-host>`) — record
  `skipped` with a one-line public-safe reason and ship. When a failure does not matter to users,
  record `fail-ship` with a one-line public-safe reason and ship.
- Notes are public commit statuses. GitHub allows 140 characters, including the prefix `pass: `,
  `skipped: `, `fail, shipping: ` or `fail: `. Never name a host, account or device in one.
- Put logs and screenshots in a comment on the release's Linear issue. Use that comment's URL as
  the evidence URL.

## Start a candidate

Use a Bash shell in the repository root. Pick a commit on `main` with green CI. If
[Verify the release gate](#verify-the-release-gate) applies to this release, read it before tagging
`v$VERSION-pre.1`.

```sh
VERSION=X.Y.Z
CANDIDATE="v$VERSION-pre.1"
git fetch origin main
SHA=$(git rev-parse origin/main)
LAST=$(gh release view --json tagName --jq .tagName)
git tag "$CANDIDATE" "$SHA"
git push origin "$CANDIDATE"
```

The prerelease tag builds the command-line archives and the signed `Meatbox.dmg`. Wait for its
release. To test the iPhone app through TestFlight, also upload it. Manual uploads reach internal
testers only.

```sh
gh workflow run testflight.yml --ref "$CANDIDATE" -f marketing_version="$VERSION"
```

Skip the upload when you install a development-signed build instead, unless
[Verify the release gate](#verify-the-release-gate) applies to this release. State in the `iphone`
note which build you tested.

## Real iPhone

Lease the agent iPhone, and release it when you finish.

```sh
phone-lease lease --agent-id "release-$VERSION" --wait 30m --ttl 1h --note "release checklist"
phone-lease release <lease-id>
```

1. Choose the build. If the phone's Apple Account holds a real Meatbox sign-in, use the
   [development-signed build](#development-signed-build). Otherwise use the TestFlight build.
   Never replace an installed Meatbox app that this run did not install.
2. Start a throwaway server that the phone can reach over [HTTPS](self-hosting.md#set-up-https),
   with the [APNs settings](signing-and-packaging.md#configure-apns) for that build.
3. [Pair the phone](self-hosting.md#connect-a-client) and allow notifications.
4. Send a card with `meatbox ask`. Open it from the push, answer it and see the receipt.
5. Run `meatbox get <request-id>` and confirm that the server has the same answer.
6. If a test Apple Account is on both the phone and the Mac, repeat steps 4 and 5 once through
   [iCloud](signing-and-packaging.md#read-and-answer-through-icloud), with the phone unpaired and
   off the server's network. Otherwise say so in the note, for example
   `push flow; iCloud skipped, no test Apple Account`.

Use [Device Farm](../.claude/skills/verify-meatbox/SKILL.md#release-checks) only when the agent
iPhone is unavailable, with at most one run per candidate. It re-signs the app, which removes push,
so record that push was not covered.

### Development-signed build

In a throwaway worktree at the candidate commit, rename the two shared Keychain groups so that the
app cannot read a real sign-in.

```sh
git grep -lE 'com\.meatbox\.(enrollment|t3-delivery)' -- Apps Sources |
  xargs perl -pi -e 's/com\.meatbox\.(enrollment|t3-delivery)/com.meatbox.release-check.$1/g'
```

[Sign for your own devices](signing-and-packaging.md#sign-for-your-own-devices) with a
`MEATBOX_BUNDLE_PREFIX` that no installed app uses, and leave `MEATBOX_ICLOUD_CONTAINER` empty.
Before you install the app, check that `EnrollmentAccessGroup` in its `Info.plist` ends in
`com.meatbox.release-check.enrollment`.

```sh
phone-lease devicectl <lease-id> device install app --device <udid> <path/to/MeatboxiOS.app>
```

## Older release

Run the command-line tools of both releases against each other's server.

```sh
umask 077
run=$(cd -- "$(mktemp -d "${TMPDIR:-/tmp}/meatbox-release.XXXXXXXX")" && pwd -P)
scripts/install.sh --version "$LAST" --install-dir "$run/old"
scripts/install.sh --version "$CANDIDATE" --install-dir "$run/new"

compat() (
  set -euo pipefail
  server="$run/$1/meatbox" client="$run/$2/meatbox" dir="$run/$1-server-$2-client"
  sample=skills/meatbox/references/examples/create/advisory_choice.json
  unset MEATBOX_TOKEN MEATBOX_APNS_KEY_PATH
  export MEATBOX_URL=http://127.0.0.1:17420 MEATBOX_STATE_DIR="$dir/client"
  mkdir "$dir"
  "$server" serve --bind 127.0.0.1:17420 --data-dir "$dir/data" --bootstrap-owner \
    --json-startup > "$dir/startup.json" &
  pid=$!
  trap 'kill "$pid"; wait "$pid" || true' EXIT
  curl -fsS --retry 30 --retry-delay 1 --retry-connrefused "$MEATBOX_URL/health" \
    > "$dir/health.json"
  MEATBOX_TOKEN=$(jq -er .ownerToken "$dir/startup.json")
  export MEATBOX_TOKEN
  "$client" project create compat > "$dir/project.json"
  "$client" ask --file "$sample" -p compat --harness standalone --poll > "$dir/ask.json"
  id=$(jq -er .requestId "$dir/ask.json")
  jq '.changeSummary = "Shorter question." | .presentation.question = "Daily or weekly?"' \
    "$sample" > "$dir/update.json"
  "$client" revise "$id" --expected-revision 1 --file "$dir/update.json" > "$dir/revise.json"
  "$client" answer "$id" --choice daily > "$dir/answer.json"
  "$client" wait "$id" --timeout 5 > "$dir/wait.json"
  jq -e '.delivery == "saved"' "$dir/wait.json"
  "$client" get "$id" > "$dir/get.json"
  jq -e '.request.revision.revision == 2 and .request.revision.state == "answered"' "$dir/get.json"
)

compat old new
compat new old
printf '%s\n' "$run"
```

A `compat` run passes only if it prints `true` twice. Then use the disposable account on
`<test-host>` for the apps:

1. Before you open the last released app, turn off its update checks so that it stays on that
   version.

   ```sh
   APP=~/Applications/Meatbox.app
   BUNDLE_ID=$(defaults read "$APP/Contents/Info" CFBundleIdentifier)
   defaults write "$BUNDLE_ID" SUEnableAutomaticChecks -bool false
   ```

2. Pair it with the candidate's server. Send a card, revise it, then answer it in the app.
3. Repeat with the candidate app and the last release's server.

## Setup walk-through

Run this before the smoke test, so that every macOS prompt is answered first. Use the disposable
account on `<test-host>`.

### Open a signed app

Open a signed app only in a macOS user that has never been signed in to an Apple Account with a
real Meatbox sign-in. In any other user it can sign in to the real server and send synthetic cards
to the owner's devices. Turning off iCloud settings or signing out is not enough. The check below
is a second guard and does not replace this rule.

`<test-user>` below is that user. Its name and how to log it in are in the owner's private notes, with
the host. Put the app in its `~/Applications`, not in `/Applications`. Take a turn before you log in,
then open its desktop with a Screen Sharing client and keep that connection open. Do not sign in to
an Apple Account if macOS offers it.

Run every command for the app inside that user's session. A plain `sudo -u` still reads the
Keychain of the user who runs it. From a checkout that `<test-user>` can read, in the same turn, run
the check and open the app only if it passes. The empty `T3CODE_HOME` keeps the app from finding
servers through T3 Code.

```sh
TEST_USER="<test-user>"
as_test_user() {
  sudo launchctl asuser "$(id -u "$TEST_USER")" sudo -u "$TEST_USER" -H "$@"
}
T3_EMPTY=$(as_test_user mktemp -d /tmp/meatbox-t3.XXXXXXXX)
as_test_user scripts/bombadil-mac.sh --check-keychain-sync &&
  as_test_user open --env T3CODE_HOME="$T3_EMPTY" "/Users/$TEST_USER/Applications/Meatbox.app"
```

When you finish, log the user out with `sudo launchctl bootout "gui/$(id -u "$TEST_USER")"`.

If you do not open the app, record the item as `skipped`.

### Reset the disposable account

Quit Meatbox. With the signed app in `~/Applications`, run this only on the disposable account. It
clears the signed app, the unsigned smoke build and their shared files. An error that a domain or
directory does not exist means that it is already clear.

```sh
APP=~/Applications/Meatbox.app
BUNDLE_ID=$(defaults read "$APP/Contents/Info" CFBundleIdentifier)
defaults delete "$BUNDLE_ID"
defaults delete com.meatbox.mac
rm -r ~/.meatbox
rm -r ~/Library/Application\ Support/Meatbox
```

### Update from the last release

1. Quit Meatbox and install the last release's `Meatbox.dmg`.
   [Reset the account](#reset-the-disposable-account), then open the app. Answer one synthetic card
   and leave one open.
2. Point the app at the candidate's feed and choose **Check for Updates…**.

   ```sh
   APP=~/Applications/Meatbox.app
   BUNDLE_ID=$(defaults read "$APP/Contents/Info" CFBundleIdentifier)
   defaults write "$BUNDLE_ID" SUFeedURL \
     "https://github.com/ericlitman/meatbox/releases/download/$CANDIDATE/appcast.xml"
   ```

3. After the update, confirm the new version, the account, the answered card and the open card.
4. Run `defaults delete "$BUNDLE_ID" SUFeedURL`.

### First install

1. Quit Meatbox and install the candidate's `Meatbox.dmg`.
   [Reset the account](#reset-the-disposable-account), then open the app and set up a local server.
2. Pair a second client with the server.
3. Open **Settings → Advanced → Local Service → Connection details** and confirm `Connected`.
4. Allow notifications and see one arrive for a new card.

Quit Meatbox.

## Mac random smoke test

Test an unsigned build of the candidate commit. The signed app's service keeps running after the app
quits, and the harness fails while any Meatbox process remains. `scripts/smoke-main.sh` builds
`origin/main`, so do not use it here.

1. On the disposable account, open the signed app and choose **Settings → Advanced → Local Service →
   Stop**. Then [reset the account](#reset-the-disposable-account).
2. In a throwaway worktree at the candidate commit, build the app and run the test.

```sh
DERIVED=$(mktemp -d "${TMPDIR:-/tmp}/meatbox-release.XXXXXXXX")
APP="$DERIVED/Build/Products/Debug/Meatbox.app"
cargo build --release -p meatbox-cli
xcodebuild -quiet -project Apps/Meatbox.xcodeproj -scheme MeatboxMac \
  -destination 'platform=macOS' -derivedDataPath "$DERIVED" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" DEVELOPMENT_TEAM="" \
  PROVISIONING_PROFILE_SPECIFIER="" MEATBOX_BUNDLE_PREFIX=com.meatbox build
REMOTE_DIR="/tmp/meatbox-release-${SHA:0:7}-$(date -u '+%Y%m%dT%H%M%SZ')"
rsync -a "$APP" scripts fixtures "<test-host>:$REMOTE_DIR/"
test-mac-run <test-host> "release-${SHA:0:7}" -- /bin/bash -c '
  set -u
  export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  cd "$1" || exit 1
  ./scripts/bombadil-mac.sh --doctor \
    --gui-wrapper "$HOME/.local/bin/bombadil-run-in-gui-session" &&
  caffeinate -u -i -d -s ./scripts/bombadil-mac.sh --disposable-account \
    --app "$1/Meatbox.app" --duration 2m --run-limit 60s \
    --gui-wrapper "$HOME/.local/bin/bombadil-run-in-gui-session" --out "$1/out" &&
  ./scripts/bombadil-mac.sh --doctor \
    --gui-wrapper "$HOME/.local/bin/bombadil-run-in-gui-session"
' _ "$REMOTE_DIR"
```

A pass needs exit 0. The [`verify-meatbox` skill](../.claude/skills/verify-meatbox/SKILL.md#drive-the-local-service)
defines the pass criteria and the rules for the disposable account. If a host fault on `<test-host>`
prevents the test from running (for example, a minimal control app also shows no Accessibility
windows) and the agent cannot clear it without the owner, record `mac-smoke` as `skipped` with a
one-line public-safe reason and ship; never pause the release to ask the owner for a host restart.

## What changed

```sh
scripts/release-checklist.sh changes "$SHA"
```

Drive the main flow of each merged ticket whose own check could not cover a real device. If there
are none, record `pass` and say so.

## Record the results

Record each item, then check the commit. `<result>` is `pass`, `fail`, `fail-ship` or `skipped`.

```sh
scripts/release-checklist.sh record "$SHA" <item> <result> "<note>" "<evidence-url>"
scripts/release-checklist.sh verify "$SHA"
```

A new result for an item replaces the earlier one.

## After a failure

1. Record `fail`. The output names the item and the merges since the last release.
2. Check Linear live for one active issue with this exact title. Update it with that output, or
   create it if none is open.

   ```sh
   linear-pp-cli issues list --team MEAT --state active --data-source live --limit 0 \
     --agent --select identifier,title |
     jq --arg title "Release checklist fails on v$VERSION" '[.[] | select(.title == $title)]'
   ```

3. After the fix merges, start the next candidate, `v$VERSION-pre.<n+1>`, on the new commit.
4. List every merge that the new candidate adds, not only the fix.

   ```sh
   git log --first-parent --oneline "<old-commit>..$SHA"
   ```

5. Run the failed item again, and any item that these merges touch. If `what-changed` already has a
   finished result, drive only these merges for it and put `carried from <old-commit>` in its note.
6. Record every other item on the new commit with its original evidence URL, its original result and
   the note `carried from <old-commit>`.

## Ship

1. [Upgrade the live server](operations.md#compatibility-and-upgrades) to `$CANDIDATE`. Installed
   Mac apps update themselves soon after the release publishes, so the server goes first.
2. Tag the candidate's exact commit. If [Verify the release gate](#verify-the-release-gate) applies
   to this release, follow its refusal step here before recording the fifth finished result.

```sh
git tag "v$VERSION" "$SHA"
git push origin "v$VERSION"
```

If the workflows refuse the tag, finish the items that they name. Then rerun both workflows without
moving the tag.

```sh
gh run list --branch "v$VERSION"
gh run rerun <run-id> --failed
```

## Verify the release gate

Run this section once on the first final release containing it (expected `v0.2.2`), and on a later
release only if the release-gate check itself changed since the last release: the `checklist` job in
[`.github/workflows/release.yml`](../.github/workflows/release.yml), the `prepare` checklist gate in
[`.github/workflows/testflight.yml`](../.github/workflows/testflight.yml) or
[`scripts/release-checklist.sh`](../scripts/release-checklist.sh). Ordinary releases skip this
section.

Never record a fake `pass`, `skipped` or `fail-ship` for an unrun or undecided check; the only
rehearsed status is a labeled `fail`, which blocks final release. Never move a tag.

### Failure and next candidate

A real failure on a candidate satisfies this step if that candidate also has a finished, untouched
item to carry. Otherwise:

1. Cut `v$VERSION-pre.1` on a green `main` commit after the last final release and before the target
   release commit. The remaining merges up to the target must leave at least one finished checklist
   item untouched, so no dummy commit or pull request is needed.
2. Wait for `v$VERSION-pre.1` to publish, then finish and record at least one untouched item on
   its commit.
3. Record one labeled rehearsal `fail` on `v$VERSION-pre.1`, for a different item from the one in
   step 2. Keep the note public-safe, within GitHub's 140-character limit including the `fail: `
   prefix, and clearly labeled as a rehearsal.
4. Follow [After a failure](#after-a-failure): keep the script's printed item and merge list in one
   Linear issue titled `Release checklist fails on v$VERSION`, marked as a rehearsal.
5. Cut `v$VERSION-pre.2` on the newer target `main` commit and wait for its release. Genuinely run
   the failed item and every item touched by the merges added since `v$VERSION-pre.1`
   (`git log --first-parent --oneline "<old-commit>..$SHA"`).
6. Carry every untouched finished item to `v$VERSION-pre.2` with its original evidence URL, its
   original result and the note `carried from <old-commit>`.
7. Close the rehearsal Linear issue after `v$VERSION-pre.2` replaces the failed status.

### Internal-only TestFlight upload

Run the manual `workflow_dispatch` TestFlight upload for a candidate even when the `iphone` check
uses a development-signed build:

```sh
gh workflow run testflight.yml --ref "$CANDIDATE" -f marketing_version="$VERSION"
```

Record the internal-testing-only audience that App Store Connect reports for that build in the
release's Linear issue. Never install that build over a real Meatbox app.

### Refusal and recovery

1. Finish all five checklist items on the final candidate commit.
2. Hold back one finished result, new or carried, whose item has no status on `$SHA`. Record the
   other four, then run `scripts/release-checklist.sh verify "$SHA"`. Continue only if it refuses
   and names only the held-back item, shown as `missing`.
3. Upgrade the live server to `$CANDIDATE`, then push the final `v$VERSION` tag on `$SHA`.
4. Confirm that the `checklist` job in `release.yml` and the `prepare` job in `testflight.yml` both
   fail naming that missing item, and that no build, signing, upload or publish job starts.
5. Record the fifth already-finished result on `$SHA`, then rerun both failed runs on the same tag
   and commit without moving the tag:

   ```sh
   gh run list --branch "v$VERSION"
   gh run rerun <run-id> --failed
   ```
