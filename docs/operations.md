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

1. Let clients sync active drafts. Keep any unsynced edits on their devices. Pause publishers,
   listeners and webhook consumers. Record request IDs, revisions and pending event IDs.
   Use `meatbox wait "$id" --timeout 5` on a known pending request without acknowledging it.
2. Stop the service and take the backup below. Keep the previous binary and settings.
3. Start the new binary on the same data directory and URL. Check health, `meatbox session`,
   the open drafts, attachments and pending events before resuming traffic.
4. If verification fails, stop the service. Use the previous binary with a fresh restore of
   the pre-upgrade backup. Reconcile any writes made after the backup before resuming.

## Back up and restore

A complete server backup includes **both** `meatbox.sqlite3` and the matching `blobs/` tree.
SQLite stores account identity, signing material, grants, drafts, requests and events.
The attachment bytes live in content-addressed files. Copying the database alone can
leave references without files and cause `missing_blob`. Encrypt the backup and restrict
access as you would for the live service.

Stop the supervisor so it cannot restart the process. For a foreground instance, press
Control-C and wait for exit. The server also handles SIGTERM. Keep the service stopped
through both copies. Use a new backup directory outside the live tree each time.
Run as the service user with SQLite's command-line shell installed.

```sh
umask 077
data=/var/lib/meatbox
backup=/var/lib/meatbox-backup
mkdir -m 700 "$backup"
sqlite3 "$data/meatbox.sqlite3" ".backup '$backup/meatbox.sqlite3'"
cp -Rp "$data/blobs" "$backup/"
```

Stop on any error. Keep a separate protected copy of the publishing CLI's state directory
and its credential. The default is `~/.meatbox`, overridden by `MEATBOX_STATE_DIR` or
`--state-dir`. Save the account profiles, standalone owner IDs and conversation routes
together. An environment-provided token must be backed up separately. If the server uses
the default `server/` subdirectory of CLI state, back it up with the procedure above.
Keep APNs keys and supervisor configuration separately.

Restore into a new, empty directory owned by the service user. Check that SQLite prints
`ok` and that the expected migration versions are present.

```sh
restored=/var/lib/meatbox-restored
mkdir -m 700 "$restored"
cp -p "$backup/meatbox.sqlite3" "$restored/"
cp -Rp "$backup/blobs" "$restored/"
sqlite3 "$restored/meatbox.sqlite3" \
  'PRAGMA integrity_check; SELECT version FROM schema_migrations ORDER BY version;'
```

Point the service's `--data-dir` at the restore. Keep its original `--public-url` and omit
`--bootstrap-owner`. Keep the original instance offline. Check the account ID, signing
public key and credential list against your records. Revoke credentials again if the
backup predates revocation. Keep consumers paused until you reconcile any acknowledgements
made after the backup. Deduplicate by event ID.

Follow the [recovery exercise](../fixtures/synthetic/walkthrough/README.md) to compare a
draft, event and downloaded image. SQLite's integrity check cannot verify external files.

## Move the endpoint

Serve the old and new HTTPS origins through proxies to the **same** server. Forward the
original host and scheme for each. While the server advertises the old URL, run this as
an owner against that URL, substituting the new origin.

```sh
meatbox endpoint-migrate https://meatbox.example.com --ttl-seconds 86400
```

The server signs the move with the account's Ed25519 key. Until expiry, authenticated
responses at the old origin carry `X-Meatbox-Endpoint-Moved`. Paired clients verify the
signature, account, source, sequence and expiry before saving the destination. Restart
with the new `--public-url` and keep both proxies available while clients reconnect.
Update `MEATBOX_URL` manually for environment credentials. Check the account ID and public
key with `meatbox session` at the new origin. Re-pair clients that miss the move before
retiring the old origin.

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
