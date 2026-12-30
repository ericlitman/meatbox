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
    https://raw.githubusercontent.com/ericlitman/meatbox/v0.2.1/scripts/install.sh &&
  sh "$installer" --version v0.2.1 &&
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

## Fast iOS and macOS UI previews with Swapify (optional)

On an Apple Silicon Mac with Xcode 26 or later, you can optionally install
[Swapify](https://github.com/tornikegomareli/swapify) if you preview iOS (26 or later) or macOS
SwiftUI apps:

```sh
brew tap tornikegomareli/swapify https://github.com/tornikegomareli/swapify
brew install tornikegomareli/swapify/swapify
```

Swapify gives you ~2s live reloads and screenshots for Before/After UI previews and mark redraws
on iOS simulators, iPhones, and macOS apps. Swapify is optional; Meatbox works without it using
normal builds.
