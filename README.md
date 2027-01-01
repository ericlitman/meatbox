![Meatbox: Your job is to answer your agents, so do it.](web/public/office.jpg)

# Meatbox

Congratulations. Your job is now answering your agents.

When five coding agents run across terminals, threads, and remote hosts, every one of them eventually stalls on a human call. Which layout ships. Whether a script can spend $40. Why a header looks off. Whether build 25 actually passes on a real phone. Meatbox pulls those questions out of buried chat tabs into one native inbox in your Mac's notch and on your iPhone, then delivers your answer straight back to the thread that asked.

- [Download for Mac (v0.2.2)](https://github.com/ericlitman/meatbox/releases/latest/download/Meatbox.dmg) or run `brew install --cask ericlitman/tap/meatbox`
- [Download for iPhone and iPad from the App Store](https://apps.apple.com/app/meatbox-answer-your-agents/id6849857469)
- [Visit meatbox.app](https://meatbox.app)

## What you do in Meatbox

### Triage from the notch, or detach a window

Click the mark under your Mac's camera or menu bar to open your inbox without switching apps. Stamp quick calls right from the notch. Choose **Detach** when a layout or report deserves a full resizable window, and **Reattach** when you finish.

<p align="center">
  <img src="docs/images/mac-notch-inbox.png" alt="Meatbox inbox open in the Mac notch showing five waiting agent decisions" width="420">
</p>

### Mark up screenshots and watch the agent redraw

Agents attach before and after frames to choice cards. Inspect them side by side or toggle between them, tap **Markup** to drop numbered spots or boxes right on the image with notes, and send your changes back. While the agent works, the card holds your notes and shows **Stop waiting** if you want to cancel the wait.

When the agent redraws, the new version lands on the same card with a push alert on your iPhone and a short answer beside every mark. Flip between **Before**, **After 1**, and **After 2** to compare rounds. If the earlier cut was better, choose **Go back to After 1**.

On Apple Silicon Macs, agents can optionally pair Meatbox with [Swapify](https://github.com/tornikegomareli/swapify) as a fast-preview companion for iOS and macOS SwiftUI apps (see [UI preview rules](skills/meatbox/references/previews.md)).

<p align="center">
  <img src="docs/images/mac-visual-review.png" alt="Meatbox visual before-and-after review on Mac showing numbered marks on a billing header redesign and the agent's replies beside each mark" width="640">
</p>

### Read real HTML briefs instead of 400-line chat walls

Tables, benchmarks, release checklists, and side-by-side tradeoffs belong in a page, not a terminal scrollback. Agents attach interactive HTML briefs that Meatbox downloads as soon as the card arrives, with no 8 MiB ceiling on iPhone, and opens in an expanded viewer.

### Check a build like a release engineer

Build check cards put the target build first and list each verification step. Pass or fail each check, switch to a **Different build** if you tested another one, and pin a Live Activity on your iPhone Lock Screen while you test. The approval button unlocks only after the checks pass.

### Answer eight kinds of decisions

| Card kind | What you do |
| --- | --- |
| Choice | Pick one concrete outcome with per-option effects, a recommendation, risk if wrong, and how to undo it. |
| Multi-select | Choose which measured items to include or recheck. |
| Build check | Approve or reject a named build against explicit checks. |
| Permission | Grant bounded spending or an irreversible action with explicit caps, risk, and recovery steps. |
| Blinded ranking | Rank anonymous variants with their model and run hidden. |
| Media review | Score images, audio with transcripts, or video items on a defined scale. |
| Open response | Supply wording, facts, or reply attachments when multiple choice does not fit. |
| Artifact | Read a reference or preview an agent sent that needs no answer. |

Choice cards support before and after frames, competing layouts, and numbered marks. Cards can also carry images, audio, video, or an interactive HTML brief. Unsent drafts stay private to your account and sync between your Mac and iPhone.

### Answer from anywhere

[Pair your iPhone](#pair-an-iphone) over Tailscale HTTPS to open attached images and HTML briefs and
answer away from your desk.

<table>
  <tr>
    <td align="center"><img src="docs/images/iphone-inbox.png" alt="Meatbox inbox on iPhone showing five waiting agent decisions" width="250"><br><sub><b>iPhone inbox</b></sub></td>
    <td align="center"><img src="docs/images/iphone-build-check.png" alt="Meatbox build check card on iPhone with target build and pass/fail checks" width="250"><br><sub><b>Target-first build check</b></sub></td>
    <td align="center"><img src="docs/images/iphone-html-brief.png" alt="Meatbox decision card on iPhone with an inline HTML benchmark brief" width="250"><br><sub><b>Inline HTML brief</b></sub></td>
  </tr>
</table>

## Works with every agent you run

- **T3 Code.** Connect once in setup or in **Settings**, then **T3 Code**. Meatbox registers its HTTP MCP server for **All projects** on your Mac. Once Meatbox has a reachable HTTPS address, it also rolls out to full-access linked T3 hosts and enrolls eligible Muse Code and Pi instances. Agents can route a card to any connected Meatbox project, even across repositories.
- **Claude Code, Antigravity, Codex, Pi, and shell scripts.** One `meatbox` binary runs both the server and the CLI. Running `meatbox install` installs the bundled [agent skill](skills/meatbox/SKILL.md) and adds `PreToolUse` hooks that catch `AskUserQuestion` in Claude Code and `ask_question` in Antigravity and route them to Meatbox automatically. Subagents, non-interactive `claude -p` runs, delegated child threads, and T3 workflow steps are skipped automatically.

## Run on Mac

You need macOS 15 or later. Download
[Meatbox.dmg](https://github.com/ericlitman/meatbox/releases/download/v0.2.2/Meatbox.dmg), open it,
drag **Meatbox** to Applications, and launch it.

Or install with Homebrew:

```sh
brew install --cask ericlitman/tap/meatbox
```

The release build is signed, notarized, universal for Apple Silicon and Intel Macs, and updates
itself automatically.

On first launch, if Meatbox finds no existing server on your Mac or network, it starts a local
server, installs the bundled agent skill, places the `meatbox` CLI at
`~/.local/share/meatbox/bin/meatbox`, and links `~/.local/bin/meatbox` when that path is free. Add
`~/.local/bin` to your shell `PATH` to run `meatbox` directly. Homebrew also links `meatbox` on
your `PATH`. The signed Mac app can register a LaunchAgent so the server stays running in the
background.

### Send a test decision

Keep Meatbox open, open Terminal, and send a card to the `local` project:

```sh
"$HOME/.local/share/meatbox/bin/meatbox" ask -p local --wait \
  --question "Which palette should we ship?" \
  --choice "light:Light:Keep the current colors" \
  --choice "dark:Dark:Switch to dark slate" \
  --recommend light \
  --if-wrong "The new colors may make text harder to read." \
  --to-undo "Revert the color changes."
```

Open Meatbox from your notch and pick an option. Terminal prints the decision event the moment you
submit.

To send a visual before-and-after review or attach an HTML brief from the CLI, add `--compare` or
`--brief`:

```sh
meatbox ask -p local --wait \
  --question "Ship the updated header?" \
  --compare "Header|before.png|after.png|Tightened spacing and bolded the title" \
  --brief report.html \
  --choice "ship:Ship it:Merge the header update" \
  --choice "hold:Hold:Keep revising"
```

If you connected to an existing server or already have another active CLI account, pass
`--account <account-id>` and your project slug (`-p <slug>`).

### Connect T3 Code (optional)

You can use Meatbox standalone. In setup, choose **Continue** to open the inbox directly.

To connect T3 Code, choose **Connect T3 Code** in setup, or open **Settings**, then **T3 Code**,
and choose **Connect…**. On the first connection, Meatbox opens T3 Code so you confirm a short code
and grant access. To add a linked host later, link it in T3 Code with Full access and return to
Meatbox, which sets it up; **Sync hosts** in **Settings** checks again. Read the
[Meatbox agent skill](skills/meatbox/SKILL.md) for return-route setup and CLI fallback.

### Pair an iPhone

Install Meatbox from the
[App Store](https://apps.apple.com/app/meatbox-answer-your-agents/id6849857469). To build it for
your own Apple team, read [Signing and packaging](docs/signing-and-packaging.md).

Your iPhone needs an HTTPS address it can reach. With Tailscale connected on both devices, open
**Settings**, then **Advanced**, then **Local Service** on your Mac. Choose **Set up Tailscale
HTTPS**, review the address, and choose **Use HTTPS**.

Next, open **Settings**, then **Account**, then **Add Device** on your Mac. On your iPhone, tap
**Scan QR code**, scan the code, and tap **Connect**.

### Install the CLI on another machine

Install the prebuilt binary and bundled skill on another Mac or Linux host without Rust:

```sh
installer=$(mktemp) &&
  curl -fsSL -o "$installer" \
    https://raw.githubusercontent.com/ericlitman/meatbox/v0.2.2/scripts/install.sh &&
  sh "$installer" --version v0.2.2 &&
  "$HOME/.local/bin/meatbox" install &&
  rm "$installer"
```

The installer downloads the prebuilt binary for macOS or Linux on `arm64` or `x64`, verifies its
SHA-256 checksum, and installs it to `~/.local/bin/meatbox`. Read
[Self-hosting Meatbox](docs/self-hosting.md) to run a standalone server without the Mac app or pair
a remote CLI client.

## Self-hosted and yours

You host the Meatbox server yourself. One `meatbox` binary runs the server and the CLI, stores
decisions in SQLite, and keeps attachments on local disk. Read the
[privacy policy](https://meatbox.app/privacy/) for where your data goes, including iCloud.

And whenever you want to check on morale in the decision department, open **Settings** and choose
**About Meatbox** on your Mac or iPhone.

## Reference and development

- [Author and validate agent requests with the Meatbox skill](skills/meatbox/SKILL.md)
- [Host Meatbox on an always-on Mac or Linux server](docs/self-hosting.md)
- [Sign, package, and configure APNs for Mac and iOS](docs/signing-and-packaging.md)
- [Upgrade, back up, restore, and move a server](docs/operations.md)
- [Read the decision wire contract and fixture tests](docs/contract.md)
- [Inspect the card design system](DESIGN.md)
- [Walk through a synthetic decision and backup restore](fixtures/synthetic/walkthrough/README.md)

To build the CLI and server from source, install Rust 1.90.0 with [rustup](https://rustup.rs/) and
run `cargo build --release -p meatbox-cli` from the repository root. On macOS, run both test suites:

```sh
cargo test --workspace
swift test
```

<details>
<summary>Agent question hooks and rule</summary>

`meatbox install` adds one line to Claude Code in its own file, `~/.claude/rules/meatbox.md`:

```text
When you need a decision, approval, or choice from the user, use the meatbox skill instead of asking in chat.
```

It never edits `CLAUDE.md`, `AGENTS.md`, or `GEMINI.md`. For Codex and Antigravity, add that line
yourself to `~/.codex/AGENTS.md` and `~/.gemini/GEMINI.md`.

It also adds a `PreToolUse` hook that redirects the agent's own question tool to Meatbox:

- Claude Code: `AskUserQuestion`, in `~/.claude/settings.json`
- Antigravity CLI 1.5.27 or later: `ask_question`, in `~/.gemini/config/hooks.json`

The question goes through as usual if anything fails or no Meatbox account is configured. The hooks
skip subagents, non-interactive `claude -p` (`sdk-cli`) runs, T3 delegated child threads
(`thread:delegated-task:`), and T3 workflow agents (`workflow:`, or `mcp:launch:` on a linked host
when T3's local thread record marks the thread as a workflow step). If that record cannot be read,
the question is redirected. An upgrade removes the `Stop` hook that earlier versions added.

```sh
meatbox hook off
meatbox hook on
meatbox hook status
```

`meatbox hook off` lasts through later installs and upgrades. It turns off only the hooks and leaves
the rule in place. `meatbox uninstall` also removes the rule file if you have not changed it. Set
`MEATBOX_HOOK_DISABLED=1` to skip the hooks for one project or process.

`~/.local/share/meatbox/hook.log` keeps only the time, agent, outcome, and a reason code.

</details>

<details>
<summary>Build the Mac app from source</summary>

You need macOS 15 or later and Xcode 16 or later. You do not need Rust. Run these commands from the
repository root to download the prebuilt helper, build the Mac app, and launch it:

```sh
sh scripts/install.sh --version v0.2.2 --install-dir target/release
xcodebuild -project Apps/Meatbox.xcodeproj -scheme MeatboxMac \
  -configuration Debug -destination 'platform=macOS' -derivedDataPath DerivedData build
open DerivedData/Build/Products/Debug/Meatbox.app
```

If your checkout changes the Rust code after `v0.2.2`, build the helper from source instead. A local
ad-hoc build runs the server only while Meatbox stays open.

</details>

<details>
<summary>Run on an iPhone Simulator</summary>

You need Xcode 26 or later with an iOS 18 or later simulator runtime. Choose an available iPhone
from the device list and set `UDID` to its identifier. If that simulator is already running, skip
the `xcrun simctl boot` command. If you changed `MEATBOX_BUNDLE_PREFIX`, substitute your bundle ID
for `com.meatbox.ios` in the launch command.

```sh
xcodebuild -project Apps/Meatbox.xcodeproj -scheme MeatboxiOS \
  -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath DerivedData build
xcrun simctl list devices available
UDID="your-simulator-identifier"
xcrun simctl boot "$UDID"
xcrun simctl bootstatus "$UDID" -b
open -a Simulator --args -CurrentDeviceUDID "$UDID"
xcrun simctl install "$UDID" DerivedData/Build/Products/Debug-iphonesimulator/MeatboxiOS.app
xcrun simctl launch "$UDID" com.meatbox.ios
```

Pair the simulator with the address your Mac server advertises: `http://127.0.0.1:7420` before HTTPS
setup, or your Tailscale HTTPS address after **Use HTTPS**. Choose **Request Approval** in the
simulator and compare the code on your Mac to approve the device.

</details>
