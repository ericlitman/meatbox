# Operating a Meatbox instance

## Compatibility and upgrades

`GET /health` reports the wire contract (`schemaVersion: 1`). Decode requests through
`VersionedDecisionRequest`. Treat an unknown schema, action or required feature as
read-only. Schema 1 writers should omit `requiredFeatures` or supply an empty list.
Upgrade the reader before trying to answer an unsupported request.

SQLite has a separate [migration history](../crates/meatbox-server/migrations).
At startup the server locks the data directory and runs migrations in one transaction.
It reapplies the idempotent identity and project setup (0001), then checks
`schema_migrations` before adding inbox and delivery (0002), push devices (0003) and the
staged upload operation (0004). Do not apply SQL files by hand.

1. Let clients sync active drafts. Keep any unsynced edits on their devices. Reply attachments
   stay on the device that added them until the answer is sent. When only those files remain
   local, the draft shows “Not sent yet”. Pause publishers, listeners and webhook consumers.
   Record request IDs, revisions and pending event IDs.
   From an owner profile, `meatbox get "$id"` shows each request's `deliveryState`. To read a
   pending event, run `meatbox wait "$id" --timeout 5` with the original publisher's credential
   and `--state-dir`, which holds the conversation route. For a T3 Code conversation, run that
   command inside the original T3 thread environment so consumer validation matches; otherwise
   inspect the request with `meatbox get "$id"` from an owner profile. Without `--ack` the event
   stays pending.
2. Stop the service and take the backup below. Keep the previous binary and settings.
3. Start the new binary on the same data directory and URL. Check health, `meatbox session`,
   the open drafts, attachments and pending events before resuming traffic.
4. If verification fails, stop the service. Use the previous binary with a fresh restore of
   the pre-upgrade backup. Reconcile any writes made after the backup before resuming.

After an app update, the Mac app updates a remote server that it set up. In that server's state
directory, `server-backup` holds the executable and data from before the last update.
`server-failed` holds the data of an update that did not start and was rolled back.
Meatbox does not replace a program that another server runs or that a service file names. To let
the update continue, stop that server and remove its service file, or give it its own copy.
Meatbox also leaves the program alone when it cannot read a service file with `meatbox` in its
name. Make that file readable, or remove it, to let the update continue.

## Back up and restore

A complete server backup includes **both** `meatbox.sqlite3` and the matching `blobs/` tree.
SQLite stores account identity, signing material, grants, drafts, requests and events.
The attachment bytes live in content-addressed files. Copying the database alone can
leave references without files and cause `missing_blob`. Encrypt the backup and restrict
access as you would for the live service.

Stop the supervisor so it cannot restart the process. For a foreground instance, press
Control-C and wait for exit. The server also handles SIGTERM. Keep the service stopped
through both copies. Use a new backup directory outside the live tree each time.

The service user cannot create directories in a root-owned `/var/lib`. Once, as an
administrator, create a parent directory that the service user owns.

```sh
install -d -o meatbox -m 0700 /var/lib/meatbox-ops
```

Run the rest as the service user. Install SQLite's command-line shell 3.38 or later.
Migration 0003 defines views with the `->>` JSON operator, which older shells cannot read.

```sh
umask 077
data=/var/lib/meatbox
backup=/var/lib/meatbox-ops/backup-$(date -u +%Y%m%dT%H%M%SZ)
mkdir -m 700 "$backup"
(cd "$backup" && sqlite3 "$data/meatbox.sqlite3" '.backup meatbox.sqlite3')
cp -Rp "$data/blobs" "$backup/"
```

Stop on any error. Keep a separate protected copy of the publishing CLI's state directory
and its credential. The default is `~/.meatbox`, overridden by `MEATBOX_STATE_DIR` or
`--state-dir`. Save the account profiles, standalone owner IDs and conversation routes
together. An environment-provided token must be backed up separately. If the server uses
the default `server/` subdirectory of CLI state, back it up with the procedure above.
Keep APNs keys and supervisor configuration separately.

Restore into a new, empty directory in the same parent. Set `backup` to the backup you are
restoring. Gate the SQLite check on both copies and confirm the copied database file is
present and non-empty (`test -s`) before SQLite opens it, so a failed copy cannot create an
empty file that reports `ok`. Stop if any command fails or if `integrity_check` prints
anything other than `ok`; do not start `meatbox serve` on a failed restore.

```sh
umask 077
restored=/var/lib/meatbox-ops/restored-$(date -u +%Y%m%dT%H%M%SZ)
mkdir -m 700 "$restored" &&
  cp -p "$backup/meatbox.sqlite3" "$restored/" &&
  cp -Rp "$backup/blobs" "$restored/" &&
  test -s "$restored/meatbox.sqlite3" &&
  check=$(sqlite3 "$restored/meatbox.sqlite3" 'PRAGMA integrity_check;') &&
  printf '%s\n' "$check" &&
  test "$check" = ok &&
  sqlite3 "$restored/meatbox.sqlite3" \
    'SELECT version FROM schema_migrations ORDER BY version;'
```

Keep the original instance offline and keep public ingress closed. Stop the reverse proxy
site, or point it away from Meatbox. A backup restores every credential, every unredeemed
pairing offer and every device pairing request that existed when it was taken. An unredeemed
offer whose expiry has not passed, or an approved pairing request, can still mint a fresh
owner credential after cutover, and any credential revoked after the backup authenticates
again until you revoke it again.

Before starting the restored service (after `integrity_check` prints `ok`), invalidate any
unredeemed pairing offers and pairing requests restored by the backup so none can be
exchanged after cutover.

```sh
sqlite3 "$restored/meatbox.sqlite3" \
  'DELETE FROM pairing_offers WHERE used_at IS NULL; DELETE FROM pair_requests;'
```

Run the isolated verification and revocation pass on a single-user host or inside an
isolated network namespace with **both** public ingress closed **and** outbound network
egress blocked. Blocking loopback access from other local users prevents a locally reachable
credential from authenticating before revocation, and blocking outbound egress prevents the
webhook dispatcher from delivering due events to webhooks belonging to credentials revoked
after the backup.

Start the restored service on a loopback port that the proxy does not forward. Keep the
original `--public-url` and omit `--bootstrap-owner`. Wait for `/health` before running CLI
commands. In a private shell, inject an owner token that was active **when the backup was
taken** as `MEATBOX_TOKEN` (a replacement owner created after the backup does not exist in
the snapshot). If you rotated away from the backup's sole managing owner afterward, first
issue a replacement owner with `meatbox token create --kind owner_device --label recovery`,
save its token in your secret manager and switch `MEATBOX_TOKEN` to it before revoking the
old owner, because the server rejects revoking the last managing owner. Check the account ID,
signing public key and credential list against your records. Set `credential_id` to each
credential revoked after the backup.

```sh
meatbox serve --bind 127.0.0.1:7421 --data-dir "$restored" \
  --public-url https://meatbox.example.com &
pid=$!
export MEATBOX_URL=http://127.0.0.1:7421
for _ in $(seq 1 50); do
  curl -fsS "$MEATBOX_URL/health" >/dev/null 2>&1 && break
  kill -0 "$pid" 2>/dev/null || break
  sleep 0.1
done
curl -fsS "$MEATBOX_URL/health" >/dev/null &&
  meatbox session &&
  meatbox token list &&
  meatbox token revoke "$credential_id"
```

Repeat the revocation for each post-backup revoked credential and check `revokedAt` in a
final `meatbox token list`. Stop the loopback service (`kill -TERM "$pid" && wait "$pid"`).
Point the supervised service's `--data-dir` at the restore, start it and then reopen public
ingress and egress. Keep consumers paused until you reconcile any acknowledgements made
after the backup. Deduplicate by event ID.

Acknowledge a collected event by its ID with `meatbox ack "$event_id"`, using the `eventId`
that `meatbox wait` printed. Do not run `meatbox wait --ack` to acknowledge an event you
already read. It acknowledges whichever event is pending first, which can be a newer one.

Follow the [recovery exercise](../fixtures/synthetic/walkthrough/README.md) to compare a
draft, event and downloaded image. SQLite's integrity check cannot verify external files.

## Move the endpoint

Serve the old and new HTTPS origins through proxies to the **same** server. Forward the
original host and scheme for each. While the server advertises the old URL, run this as
an owner against that URL, substituting the new origin.

```sh
meatbox endpoint-migrate https://meatbox.example.com --ttl-seconds 86400
```

The server signs the move with the account's Ed25519 key. Until expiry, identity and
authenticated responses at the old origin carry `X-Meatbox-Endpoint-Moved`. Paired clients
verify the signature, account, source, sequence and expiry before saving the destination.
Restart with the new `--public-url` right after signing. Apps send credentials only to an
origin whose signed identity names that origin, so they reconnect after the restart. Keep
both proxies available while clients reconnect.
Update `MEATBOX_URL` manually for environment credentials. Check the account ID and public
key with `meatbox session` at the new origin. Re-pair apps and owner devices that miss the
move before retiring the old origin.

Do not re-pair a publishing CLI in its existing state directory. Pairing replaces its saved
credential, and the default standalone owner ID belongs to the credential. The new
credential cannot see events for conversations the old one published. `meatbox wait` times
out, and a new `ask` in the same conversation fails with `handoff_required`. Keep the
existing credential and send it to the new origin through the environment instead. First
inspect the saved profiles in the publisher's state directory locally so you select the
exact profile matching the moved account rather than sending another account's token from
`active`.

```sh
state=${MEATBOX_STATE_DIR:-$HOME/.meatbox}
jq -r '[.accountId, .publicUrl, .credentialKind, input_filename] | @tsv' \
  "$state"/accounts/*/profile.json
```

Set `profile` to the matching `profile.json` path from that table, then load its token and
point it at the new origin.

```sh
MEATBOX_TOKEN=$(jq -er .token "$profile")
export MEATBOX_STATE_DIR="$state" MEATBOX_TOKEN MEATBOX_URL=https://meatbox.example.com
meatbox session
```

Run the publisher's `wait`, `ack` and `listen` commands from this shell with the same state
directory, and omit `--account` (passing `--account` loads the saved profile with the old
URL instead of `MEATBOX_URL`).

## Export, revoke and delete

For a readable export, use a private directory outside the checkout. Set `id` to a request
ID from the list. Repeat the second command for each request you need.

```sh
umask 077
meatbox list --state all > requests.json
meatbox get "$id" > "$id.json"
```

These exports contain visible metadata and outcomes. For media and a restorable account,
retain the full backup. To disable a credential, use another owner session. Choose the
target's `credentialId` from the list and set `credential_id` to that ID.

```sh
meatbox token list
meatbox token revoke "$credential_id"
meatbox token list
```

Check `revokedAt`. The old credential must now receive HTTP 401 from `GET /v1/session`.
The server rejects attempts to revoke the last managing owner.

- To remove local account data, sync or export drafts first. Use **Revoke on This Mac…**
  or **Remove from iPhone** in settings. Verify server revocation separately.
- For a dedicated CLI state directory, stop its clients, unset the environment credentials
  and delete that directory. Check for other accounts and the default server directory
  before deleting shared state.
- To delete the hosted account, retire its service and remove the entire server data
  directory, including SQLite sidecars and blobs. There is no CLI account-delete command.
  Remove client copies, exports, keys and backups according to your retention policy.
