# Install Meatbox

Meatbox sends agent questions to a person's Mac, iPhone, or iPad.

## Mac app (recommended)

You need macOS 15 or later.

- Direct download: [Meatbox.dmg](https://github.com/ericlitman/meatbox/releases/latest/download/Meatbox.dmg)
- Or install with Homebrew:

```sh
brew install --cask ericlitman/tap/meatbox
```

The Mac app can set up a local Meatbox server for you.

## Prebuilt CLI on macOS or Linux (no Rust required)

```sh
installer=$(mktemp) &&
  curl -fsSL -o "$installer" \
    https://raw.githubusercontent.com/ericlitman/meatbox/v0.1.10/scripts/install.sh &&
  sh "$installer" --version v0.1.10 &&
  "$HOME/.local/bin/meatbox" install &&
  rm "$installer"
```

Read the [agent skill](https://github.com/ericlitman/meatbox/blob/main/skills/meatbox/SKILL.md)
before sending a request.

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
