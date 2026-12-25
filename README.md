# Meatbox

Congratulations. Your job is now answering your agents.

Meatbox puts their questions in one inbox on your Mac and iPhone. Compare two layouts, approve a
purchase, or tell an agent what to fix. Your answer goes back to the thread that asked.

## Run on Mac

You need macOS 15 or later. Download
[Meatbox.dmg](https://github.com/ericlitman/meatbox/releases/download/v0.1.10/Meatbox.dmg), open
it, drag **Meatbox** to Applications, and open it.

Or install it with Homebrew.

```sh
brew install --cask ericlitman/tap/meatbox
```

The release build is signed, notarized, and universal for Apple Silicon and Intel Macs.
The signed Mac app checks for and installs updates automatically.

If Meatbox finds no existing server on your Mac or network, it starts a local server on first
launch. It installs the bundled agent skill and places the `meatbox` CLI at
`~/.local/share/meatbox/bin/meatbox`. It also links `~/.local/bin/meatbox` to the CLI when no file
is there. Add `~/.local/bin` to your shell's `PATH` to run `meatbox` directly. Homebrew also links
`meatbox` on your `PATH`.

The signed release app can register a LaunchAgent so the server keeps running in the background.

Click the mark below your Mac's camera or menu bar to open your inbox. Choose **Detach** on a
review to open it in a resizable window. Choose **Reattach** to return it to the notch.

<details>
<summary>Build from source instead</summary>

You need macOS 15 or later and Xcode 16 or later. You do not need Rust. Run these commands from
the repository root to download the prebuilt helper, build the Mac app, and launch it.

```sh
sh scripts/install.sh --version v0.1.10 --install-dir target/release
xcodebuild -project Apps/Meatbox.xcodeproj -scheme MeatboxMac \
  -configuration Debug -destination 'platform=macOS' -derivedDataPath DerivedData build
open DerivedData/Build/Products/Debug/Meatbox.app
```

If your checkout changes the Rust code after `v0.1.10`, build the helper from source instead, as
[Docs and development](#docs-and-development) describes. A local ad-hoc build runs the server only
while Meatbox stays open.

</details>

## Send a decision

If this Mac started a fresh local server and has no earlier active CLI account, keep Meatbox
open, open Terminal, and send a test decision to the `local` project.

```sh
"$HOME/.local/share/meatbox/bin/meatbox" ask -p local --wait \
  --question "Which palette should we ship?" \
  --choice "light:Light:Keep the current colors" \
  --choice "dark:Dark:Switch to dark slate" \
  --recommend light \
  --if-wrong "The new colors may make text harder to read." \
  --to-undo "Revert the color changes."
```

If you connected to an existing server or already have another active CLI account, pass
`--account <account-id>` and your project slug (`-p <slug>`), or install the CLI below first.

Open Meatbox on your Mac and pick an option. Terminal prints the decision event after you submit
your answer.

## Connect T3 Code

You can use Meatbox without T3 Code. In setup, choose **Continue** to open the inbox directly.

To connect T3 Code, choose **Connect T3 Code** in setup, or open **Settings**, then **T3 Code**,
and choose **Connect…**. Follow the prompts to approve access. On the first connection, Meatbox
opens T3 Code so you can confirm a short code and grant access.

Meatbox registers its HTTP MCP server for **All projects** on this Mac. Once Meatbox has a
reachable HTTPS address, it also rolls out to full-access linked T3 hosts and enrolls eligible
Muse Code and Pi instances.

T3 Code agents call Meatbox's HTTP MCP tools directly. Read the
[Meatbox agent skill](skills/meatbox/SKILL.md) for return-route setup and CLI fallback.

## Pair an iPhone

Install the beta from [TestFlight](https://testflight.apple.com/join/sPZmghw7). To build it for your
own Apple team, follow [Signing and packaging](docs/signing-and-packaging.md).

Your iPhone needs an HTTPS address it can reach. If you use Tailscale, connect both devices to
your tailnet. On your Mac, open **Settings**, then **Advanced**, then **Local Service**. Choose
**Set up Tailscale HTTPS**, review the address, and choose **Use HTTPS**.

On your Mac, open **Settings**, then **Account**, then **Add Device**. On your iPhone, tap
**Scan QR code**, scan the code, and tap **Connect**.

<details>
<summary>Run on an iPhone Simulator instead</summary>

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

Pair the simulator with the address your Mac server advertises: `http://127.0.0.1:7420` before
HTTPS setup, or your Tailscale HTTPS address after **Use HTTPS**. Choose **Request Approval** in
the simulator and compare the code on your Mac to approve the device.

</details>

## Install the CLI on another machine

Install the prebuilt binary and bundled skill on another Mac or Linux host without Rust.

```sh
installer=$(mktemp) &&
  curl -fsSL -o "$installer" \
    https://raw.githubusercontent.com/ericlitman/meatbox/v0.1.10/scripts/install.sh &&
  sh "$installer" --version v0.1.10 &&
  "$HOME/.local/bin/meatbox" install &&
  rm "$installer"
```

The installer downloads the prebuilt binary for macOS or Linux on `arm64` or `x64`, verifies its
SHA-256 checksum, and installs it to `~/.local/bin/meatbox`. Add `~/.local/bin` to your `PATH`
to run `meatbox` directly.

Claude Code, Codex, Gemini, Pi, and shell scripts use the CLI with the installed skill. Read
[Self-hosting Meatbox](docs/self-hosting.md) to host a server without the Mac app or pair a
remote CLI client.

## What lands in your inbox

| Decision type | What you do |
| --- | --- |
| Choice | Pick one concrete outcome with per-option effects, a recommendation, and optional add-ons. |
| Multi-select | Select which measured items to recheck or include. |
| Build check | Approve or reject a named build against explicit checks. |
| Permission | Grant bounded spending or an irreversible action with explicit caps, risk, and recovery steps. |
| Blinded ranking | Rank anonymous variants with their model and run hidden. |
| Media review | Score images, audio, or video items independently on a defined scale. |
| Open response | Supply copy, facts, or reply attachments when multiple choice does not fit. |

Any decision can carry before and after frames, competing layouts with clickable pins, audio with
transcripts, video, or an interactive HTML brief that opens in an expanded sheet. Agents can also
send a read-only artifact when they need no answer.

You host the Meatbox server yourself. One `meatbox` binary runs the server and the CLI. It stores
decisions in SQLite and attachments on disk. Unsent drafts stay private to your account and sync
between your Mac and iPhone.

## Docs and development

Use these guides for agent authoring, hosting, packaging, operations, and testing.

- [Author and validate agent requests with the Meatbox skill](skills/meatbox/SKILL.md)
- [Host Meatbox on an always-on Mac or Linux server](docs/self-hosting.md)
- [Sign, package, and configure APNs for Mac and iOS](docs/signing-and-packaging.md)
- [Upgrade, back up, restore, and move a server](docs/operations.md)
- [Read the decision wire contract and fixture tests](docs/contract.md)
- [Inspect the card design system](DESIGN.md)
- [Walk through a synthetic decision and backup restore](fixtures/synthetic/walkthrough/README.md)

To build from source, install Rust 1.90.0 with [rustup](https://rustup.rs/) and run
`cargo build --release -p meatbox-cli` from the repository root. On macOS, run both test suites
from the repository root.

```sh
cargo test --workspace
swift test
```

### Agent question hooks and rule

`meatbox install` adds one line to Claude Code in its own file, `~/.claude/rules/meatbox.md`:

```text
When you need a decision, approval, or choice from the user, use the meatbox skill instead of asking in chat.
```

It never edits `CLAUDE.md`, `AGENTS.md` or `GEMINI.md`. For Codex and Antigravity, add that line
yourself to `~/.codex/AGENTS.md` and `~/.gemini/GEMINI.md`.

It also adds a `PreToolUse` hook that redirects the agent's own question tool to Meatbox:

- Claude Code: `AskUserQuestion`, in `~/.claude/settings.json`
- Antigravity CLI 1.5.27 or later: `ask_question`, in `~/.gemini/config/hooks.json`

The question goes through as usual if anything fails or no Meatbox account is configured. The hooks
skip subagents, non-interactive `claude -p` (`sdk-cli`) runs, T3 delegated child threads
(`thread:delegated-task:`) and T3 workflow agents (`workflow:`, or `mcp:launch:` on a linked host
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

`~/.local/share/meatbox/hook.log` keeps only the time, agent, outcome and a reason code.
