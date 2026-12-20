# Install Meatbox

Meatbox sends agent questions to a person's Mac or iPhone. Install Git,
[rustup](https://rustup.rs/) and native build tools first. On macOS, use Xcode Command Line Tools.

## Install the CLI and agent skill

```sh
git clone https://github.com/ericlitman/meatbox.git
cd meatbox
cargo install --locked --path crates/meatbox-cli
meatbox install
```

Read the [agent skill](https://github.com/ericlitman/meatbox/blob/main/skills/meatbox/SKILL.md)
before sending a request.

## Run the local service

If the Mac app already runs the service on port 7420, skip this command.

```sh
meatbox serve
```

Leave the service running. In another terminal, check for `"status":"ok"`.

```sh
curl -fsS http://127.0.0.1:7420/health
```

For owner credentials, pairing and a reachable HTTPS address for a physical iPhone,
follow the
[self-hosting guide](https://github.com/ericlitman/meatbox/blob/main/docs/self-hosting.md).
