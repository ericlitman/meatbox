# Install Meatbox

Meatbox sends agent questions to a person's Mac, iPhone, or iPad.

## Mac app (recommended)

You need macOS 15 or later. Download the signed, notarized universal disk image:

- Direct download: [Meatbox.dmg](https://github.com/ericlitman/meatbox/releases/latest/download/Meatbox.dmg)
- Or install with Homebrew:

```sh
brew install --cask ericlitman/tap/meatbox
```

If first launch finds no existing Meatbox server on your network, through T3 Code, or synced
from another device, Meatbox starts a local server on port `7420`, installs the bundled agent
skill, and places the `meatbox` CLI at `~/.local/share/meatbox/bin/meatbox` (linked into
`~/.local/bin` when on `PATH`; Homebrew also links `meatbox` on your `PATH`). If the Mac app
connects to an existing server instead, it skips local setup. Use the prebuilt CLI below if you
also want the CLI on this Mac.

## Prebuilt CLI on macOS or Linux (no Rust required)

```sh
installer=$(mktemp) &&
  curl -fsSL -o "$installer" \
    https://raw.githubusercontent.com/ericlitman/meatbox/v0.1.2/scripts/install.sh &&
  sh "$installer" --version v0.1.2 &&
  "$HOME/.local/bin/meatbox" install &&
  rm "$installer"
```

Read the [agent skill](https://github.com/ericlitman/meatbox/blob/main/skills/meatbox/SKILL.md)
before sending a request.

## Run or verify the local service

If the Mac app already runs the service on port `7420`, skip this step. If `meatbox` is on your
`PATH`, such as after a Homebrew or source install, `meatbox serve` also works.

```sh
"$HOME/.local/bin/meatbox" serve
```

In another terminal, check for `"status":"ok"`.

```sh
curl -fsS http://127.0.0.1:7420/health
```

## Build from source (optional)

Install Rust 1.90.0 with [rustup](https://rustup.rs/), then build the CLI from the repository:

```sh
git clone https://github.com/ericlitman/meatbox.git
cd meatbox
cargo install --locked --path crates/meatbox-cli
meatbox install
```

For owner credentials, iPhone or iPad pairing, and a reachable HTTPS address, follow the
[self-hosting guide](https://github.com/ericlitman/meatbox/blob/main/docs/self-hosting.md).
