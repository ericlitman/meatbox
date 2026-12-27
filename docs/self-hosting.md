# Self-hosting Meatbox

One process serves one account. Use a local filesystem for the database and uploads.
Give a dedicated service user exclusive write access to the data directory (mode 0700).
The examples use `/var/lib/meatbox` and a binary installed at `/usr/local/bin/meatbox`.

## Install the service and CLI

On macOS, install Xcode Command Line Tools. On Linux, install a C compiler, linker and
build tools. Install [rustup](https://rustup.rs/) and run one of these commands from the
repository root on each target platform.

- `cargo install --path crates/meatbox-cli --locked` installs `meatbox` in Cargo's bin directory.
- `cargo build --release -p meatbox-cli` builds `target/release/meatbox` with Cargo's default
  target directory. Install the executable at the service path above, or adjust the examples.

The Mac app can also [bundle the binary](signing-and-packaging.md) at
`Meatbox.app/Contents/Helpers/meatbox`. **Start Service** passes `--exit-on-stdin-eof`
so the helper stops when the app exits. For a durable service with its own URL and storage,
use the supervisor below without this flag.
Keep the app helper stopped when another process owns port 7420.

## Set up HTTPS

Point a hostname you control at the proxy and replace `meatbox.example.com` throughout.
Use a certificate trusted by all devices. Bind Meatbox to loopback on the same host.
The public URL advertises the endpoint in health, account and pairing responses. It does
not enable TLS. On a physical iPhone, loopback points to the phone.

For Caddy, a minimal site in the Caddyfile is enough.

```caddyfile
meatbox.example.com {
    reverse_proxy 127.0.0.1:7420
}
```

With nginx, proxy the entire origin to `http://127.0.0.1:7420`. With Tailscale Serve,
publish that same upstream over HTTPS and use the URL Serve assigns as the public URL.
Preserve paths, query strings, authorization, Meatbox headers and upload bodies. Have
the proxy set `X-Forwarded-Host` and `X-Forwarded-Proto` from the external request for
[endpoint moves](operations.md#move-the-endpoint). Allow long polls and size the proxy's
upload limit for your media.

## Bootstrap once

Run as the service user. Check the numeric bind address and advertised URL first.

```sh
meatbox serve --check --bind 127.0.0.1:7420 \
  --public-url https://meatbox.example.com --json-startup
```

This exits before binding, opening storage or loading APNs. Start the real service in a
private terminal with logging disabled.

```sh
meatbox serve --bind 127.0.0.1:7420 --data-dir /var/lib/meatbox \
  --public-url https://meatbox.example.com --bootstrap-owner --json-startup
```

Save `ownerToken` from the first JSON line in a secret manager. Meatbox issues it only
when the credentials table is empty. Keep it out of logs, shell history and unit files.
Stop with Control-C. Start the same binary with the same data directory and URL under
one supervisor. Omit the bootstrap flags.

### macOS launchd

Install this plist as a system LaunchDaemon, owned by root and writable only by root,
with an existing `meatbox` service user. Load it in the system domain with launchd.

```xml
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
  <key>Label</key><string>com.example.meatbox</string>
  <key>UserName</key><string>meatbox</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/local/bin/meatbox</string>
    <string>serve</string>
    <string>--bind</string><string>127.0.0.1:7420</string>
    <string>--data-dir</string><string>/var/lib/meatbox</string>
    <string>--public-url</string><string>https://meatbox.example.com</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
</dict>
</plist>
```

### Linux systemd

Install this unit as `/etc/systemd/system/meatbox.service`. Create the `meatbox` user
before bootstrap. Reload systemd, then enable and start the unit.

```ini
[Unit]
Description=Meatbox decision service
After=network.target

[Service]
User=meatbox
StateDirectory=meatbox
StateDirectoryMode=0700
UMask=0077
ExecStart=/usr/local/bin/meatbox serve --bind 127.0.0.1:7420 \
    --data-dir /var/lib/meatbox --public-url https://meatbox.example.com
Restart=on-failure

[Install]
WantedBy=multi-user.target
```

## Connect a client

In a private shell, inject the saved owner token as `MEATBOX_TOKEN` from your secret manager.
Set the matching URL. Check the endpoint in the health response and the account in the session.

```sh
export MEATBOX_URL=https://meatbox.example.com
curl -fsS "$MEATBOX_URL/health"
meatbox session
meatbox pair create --kind owner_device --label reviewer --short-code
```

Create a separate offer for each trusted device. The default owner offer grants full access
and expires after five minutes. Share the pairing link or short code privately.
On first launch, use **Connect your inbox**. For another account, choose **Settings →
Account → Add account**. Paste the link or enter the code with the server address.
If you opened a link from another app, review the address and choose **Continue**.
Check the account, access and expiry, then choose **Connect**.

To pair an iPhone by camera, open **Settings → Account → Show pairing QR code** on
Mac and paste a fresh device link. The Mac checks the offer without using it. Choose
**Scan QR code** on iPhone. A physical phone needs a reachable HTTPS server address.

For a CLI device, use `meatbox join -- "$PAIRING_URI"` with the offer in `PAIRING_URI`.
Unset `MEATBOX_URL` and `MEATBOX_TOKEN` to use the saved profile.

`meatbox pair inspect` and `meatbox join` accept the offer only as a command-line argument.
While either runs, other users on the host can read it with `ps`. Until it is redeemed or
expires, an owner offer grants full access to whoever joins first. On a shared multi-user
host, pair owner devices in the apps, or join from a single-user host or one that mounts
`/proc` with `hidepid=2`. For an agent on a shared host, create a project first (or choose an
existing project) and offer only the access it needs, for example:

```sh
meatbox project create walkthrough --display-name Walkthrough
meatbox pair create --kind publisher -p walkthrough
```

After each join, run `meatbox token list` from an owner session and revoke any credential
you do not recognize.

## Optional delivery services

Without [APNs](signing-and-packaging.md#configure-apns), the server sends no push alert or
background wake. A Mac app built with [iCloud alerts](signing-and-packaging.md#iphone-alerts-through-icloud)
sends iPhone alerts instead, and an iPhone that is not paired can
[read and answer through iCloud](signing-and-packaging.md#read-and-answer-through-icloud).
The running Mac app and foreground iPhone app use
[live sync](contract.md#live-inbox-alerts) and can show local alerts with notification
permission. With an older server that lacks live sync, they poll every 15 seconds and
leave alerts to APNs.

Without T3 Code, use `meatbox ask --file "$sample" --harness standalone` with a
[creation manifest](../fixtures/synthetic/walkthrough/manifest.json). Bootstrap creates no
projects. First create the one the manifest names, or pass `-p` with an existing project.

```sh
meatbox project create walkthrough --display-name Walkthrough
```

Choose one mode.

| Add to the command | How to receive the event |
| --- | --- |
| `--poll` | Return immediately. Use `meatbox wait "$id"`, then `meatbox ack` with its `eventId`. |
| `--wait` | Block for the first event. Acknowledge it separately with `meatbox ack "$event_id"`. |
| No extra flag | Run `meatbox listen --jsonl` to deliver and acknowledge events. |
| `--webhook-url "$url"` | Send to a standalone webhook. Keep the URL private. |

Each command saves its route on the conversation, which defaults to one per credential.
Without a mode flag, `ask` reuses the saved route, including a webhook URL from an earlier
`--webhook-url`. To move to `meatbox listen --jsonl`, start a new conversation with
`--conversation` and an ID you have not used, and pass the same ID to `listen`.

Use the original publisher's credential and state directory for collection. Webhooks can
reach public addresses by default. Add `--allow-private-webhooks` to **serve** only if
you trust publishers to request delivery to private and loopback addresses.

## T3 return delivery

Install T3 and connect the originating T3 project and the card's Meatbox project first. They can
be different projects. Removing either connection holds delivery. Follow the
[thread setup](../skills/meatbox/references/t3.md#connect-a-staged-request) in the originating
thread.
MCP installation tokens work only at `/mcp`. A CLI publisher with route permission can
use `POST /v1/t3/return-route/challenge` and `POST /v1/t3/return-route` with the same
arguments as the corresponding MCP tools. An account owner can also bind a staged
request for another publisher. Only the original publisher can publish it. Meatbox checks
the current server binding when you submit a decision. A saved webhook URL alone leaves
the decision staged.

On both paths the thread shows one short message with no IDs or card content. The agent then lists
its own updates with the MCP `updates` tool or `meatbox updates`.

A webhook task from an earlier version keeps its old text until Meatbox next wakes that thread.
With a T3 grant that covers the thread's permissions, Meatbox then changes only the text of the
task. It leaves a task that you edited alone. T3 refuses the change when the thread has more
permissions than the grant. `meatbox setup t3` creates a grant that covers threads that ask for
approval. For other threads, `ask` and the MCP `updates` tool then return the change as
`setup.schedule_task`, and the thread's own agent makes it. Without a grant, the text changes when
the thread connects again. The old text still works.

With Connect on, Meatbox posts only account, request ID, event ID and thread link.
The task queues a continuing session and deduplicates on event ID. When a T3 grant is
configured, Meatbox reads the task independently. The relay must be `https://relay.t3.codes`.
A 2xx response records transport acceptance. If Meatbox read the task's deduplication from
T3, it retries until acknowledgement or a hold. Without a T3 grant, it stops after the first
2xx response. The seven-day replay window includes the request deadline and up to 24 hours of
offline buffering. A verified shorter delivery age reduces the buffer allowance.

With Connect off, Meatbox verifies a fresh disabled task, then queues wakes directly
from `meatbox serve`. Pending T3 questions and approvals defer delivery. After an uncertain
send, only the same direct grant may replay the same message key. A changed grant, linked
environment or replaced route can leave the event on hold. Use authenticated event detail
to inspect the receipt and handle the event once before acknowledgement.

### Connect the server to T3 Code

The server needs its own T3 grant to open conversations and deliver directly. On the server
host, open T3 Code and run:

```sh
meatbox setup t3
```

This creates a 30-day T3 session, checks it against the local T3 Code and saves the grant for
the service that the Mac app installed. macOS uses the login keychain. Linux uses an encrypted
credential for the user service, needs systemd 258 or later and restarts the service. Run the
command again before the grant expires. **Settings → T3 Code** on the Mac shows whether the
server's grant works. To end an older grant, find it with `t3 auth session list` and run
`t3 auth session revoke <session-id>`.

For another secret store, pipe `meatbox setup t3 --stdout` into it and have the supervisor
pipe the saved grant to `meatbox serve --t3-grant-stdin`. That server reads the grant once, so
restart it after each renewal.

### Linux credentials

For your own system service, run `meatbox setup t3 --stdout` as the user that runs T3 Code
and pipe the grant into `systemd-creds encrypt`. The command refuses to print to a terminal.
Keep the grant out of plain files, shell arguments, environment variables and logs. Write a
new file, then move it into place, so a failed renewal keeps the current grant.

```sh
set -o pipefail
meatbox setup t3 --stdout \
  | sudo systemd-creds encrypt --name=meatbox-t3 - /etc/credstore.encrypted/meatbox-t3.new \
  && sudo mv /etc/credstore.encrypted/meatbox-t3.new /etc/credstore.encrypted/meatbox-t3
```

Add this line to the service unit and restart the service.

```ini
[Service]
LoadCredentialEncrypted=meatbox-t3:/etc/credstore.encrypted/meatbox-t3
```

The worker reads `meatbox-t3` under systemd's `CREDENTIALS_DIRECTORY` on tmpfs or ramfs.
Replace the encrypted credential and restart on expiry or revocation. For a signed Mac use the
[Keychain handoff](signing-and-packaging.md#t3-delivery-on-mac).
