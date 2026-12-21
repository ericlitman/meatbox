# Recover a decision and an open draft

The [manifest](manifest.json) and [chart](bars.png) contain only synthetic data. Keep the two
files together. The required conversation link uses a synthetic address. Replace
`presentation.threadUrl` with the originating conversation when adapting this example.
The CLI resolves the PNG relative to the manifest and computes its digest.

Use a private Bash shell in the repository root with the [CLI installed](../../../README.md),
`curl`, `jq` and SQLite's command-line shell 3.38 or later. Older shells cannot read the
server's views, which use the `->>` JSON operator. Use an available loopback port and a
fresh temporary directory.
Keep this shell open for the whole exercise. Stop on any unexpected error.

## Start a new account

```sh
umask 077
run=$(cd -- "$(mktemp -d "${TMPDIR:-/tmp}/meatbox.XXXXXXXX")" && pwd -P)
data="$run/data"
backup="$run/backup"
restored="$run/restored"
export MEATBOX_STATE_DIR="$run/publisher"
export MEATBOX_URL=http://127.0.0.1:17420
unset MEATBOX_TOKEN MEATBOX_APNS_KEY_PATH
meatbox serve --bind 127.0.0.1:17420 --data-dir "$data" --bootstrap-owner \
  --json-startup > "$run/startup.json" &
pid=$!
for _ in $(seq 1 50); do
  curl -fsS "$MEATBOX_URL/health" >/dev/null 2>&1 && break
  kill -0 "$pid" 2>/dev/null || break
  sleep 0.1
done
```

Wait for startup. Confirm that health reports schema 1 and the expected endpoint.
The startup file contains the owner token. Keep the entire directory private.

```sh
curl -fsS "$MEATBOX_URL/health"
MEATBOX_TOKEN=$(jq -er .ownerToken "$run/startup.json")
export MEATBOX_TOKEN
meatbox project create walkthrough
meatbox pair create --kind owner_device --label reviewer > "$run/offer.json"
uri=$(jq -er .pairingUri "$run/offer.json")
(
  unset MEATBOX_TOKEN MEATBOX_URL
  export MEATBOX_STATE_DIR="$run/reviewer"
  meatbox pair inspect "$uri"
  meatbox join --device-name reviewer -- "$uri"
  meatbox session > "$run/reviewer.json"
)
```

The subshell uses an independent CLI profile. `pair inspect` and `join` take the offer as
an argument, which other users on a shared host can read with `ps`. Run this exercise on a
single-user machine, and see [Connect a client](../../../docs/self-hosting.md#connect-a-client)
before pairing on a shared host. To review in the Mac or simulator app,
create a fresh [pairing offer](../../../docs/self-hosting.md#connect-a-client) for each
app and use the same server address. Leave the chart unanswered until the next step.

## Publish and save

```sh
sample=fixtures/synthetic/walkthrough/manifest.json
meatbox check --file "$sample"
meatbox ask --file "$sample" --harness standalone --poll > "$run/ask.json"
id=$(jq -er .requestId "$run/ask.json")
hex=$(jq -er '.request.evidence.attachments[0].availability.digest | split(":")[1]' \
  "$run/ask.json")
```

Expect `pass: true` and one PNG. Keep a second request open so its draft stays active
when the reviewer answers the chart. Use the following helper only with the local
service. It reads the owner credential from standard input.

```sh
api() {
  printf 'Authorization: Bearer %s\n' "$MEATBOX_TOKEN" |
    curl -fsS -H @- -H 'X-Meatbox-Schema-Version: 1' "$@"
}
meatbox ask --harness standalone --poll -p walkthrough \
  --question 'Which caption should we use?' > "$run/open.json"
open_id=$(jq -er .requestId "$run/open.json")
account=$(meatbox session | jq -er .accountId)
drafts="$MEATBOX_URL/v1/requests/$open_id/drafts"
jq -n --arg account "$account" --arg request "$open_id" '{
  baseRevision:1, expectedVersion:0, draft:{
    accountId:$account, requestId:$request, baseRevision:1, items:[], scopeExtensions:[],
    generalNote:"Three imaginary measurements", updatedAt:"2026-01-01T00:00:00Z"
  }
}' > "$run/draft.json"
api -X PUT -H 'Content-Type: application/json' --data-binary @"$run/draft.json" "$drafts"
api "$drafts?baseRevision=1" > "$run/draft-before.json"
(
  unset MEATBOX_TOKEN MEATBOX_URL
  meatbox --state-dir "$run/reviewer" answer "$id" --choice label
)
meatbox wait "$id" --timeout 5 > "$run/before.json"
jq -e '.delivery=="saved"' "$run/before.json"
api "$MEATBOX_URL/v1/blobs/$hex" > "$run/before.png"
cmp fixtures/synthetic/walkthrough/bars.png "$run/before.png"
```

## Stop, back up and restore

Use the same [backup procedure](../../../docs/operations.md#back-up-and-restore) as a
hosted instance. Wait for the original process to exit. Keep the publisher's state.

```sh
kill -TERM "$pid"
wait "$pid"
pid=
mkdir -m 700 "$backup" &&
  (cd -- "$backup" && sqlite3 "$data/meatbox.sqlite3" '.backup meatbox.sqlite3') &&
  cp -Rp "$data/blobs" "$backup/" &&
  mkdir -m 700 "$restored" &&
  cp -p "$backup/meatbox.sqlite3" "$restored/" &&
  cp -Rp "$backup/blobs" "$restored/" &&
  test -s "$restored/meatbox.sqlite3" &&
  check=$(sqlite3 "$restored/meatbox.sqlite3" 'PRAGMA integrity_check;') &&
  printf '%s\n' "$check" &&
  if test "$check" = ok; then
    meatbox serve --bind 127.0.0.1:17420 --data-dir "$restored" &
    pid=$!
    for _ in $(seq 1 50); do
      curl -fsS "$MEATBOX_URL/health" >/dev/null 2>&1 && break
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
    done
    curl -fsS "$MEATBOX_URL/health" >/dev/null
  fi
```

Expect a new startup line. If SQLite reports anything other than `ok`, the service does not
start and the exercise stops here. Compare all three responses before acknowledging. Each
`cmp` exits silently on a byte-for-byte match. The chain stops at the first failure and
acknowledges the event only after every comparison passes.

```sh
meatbox get "$open_id" | jq -e '.request.revision.state=="open"' &&
  api "$drafts?baseRevision=1" > "$run/draft-after.json" &&
  meatbox wait "$id" --timeout 5 > "$run/after.json" &&
  api "$MEATBOX_URL/v1/blobs/$hex" > "$run/after.png" &&
  cmp "$run/draft-before.json" "$run/draft-after.json" &&
  cmp "$run/before.json" "$run/after.json" &&
  cmp "$run/before.png" "$run/after.png" &&
  event_id=$(jq -er .eventId "$run/before.json") &&
  meatbox ack "$event_id" > "$run/ack.json" &&
  jq -e --arg event "$event_id" '.delivery=="acknowledged" and .eventId==$event' \
    "$run/ack.json"
```

## Revoke the reviewer

```sh
meatbox token list
reviewer_id=$(jq -er .credentialId "$run/reviewer.json")
meatbox token revoke "$reviewer_id"
unset MEATBOX_TOKEN MEATBOX_URL
meatbox --state-dir "$run/reviewer" session
```

The last command should fail with HTTP 401 and exit code 5. Stop the restored service.

```sh
kill -TERM "$pid"
wait "$pid"
printf '%s\n' "$run"
```

Remove any test accounts from the apps. Delete the printed temporary directory after
checking its path. Close the shell to discard the test settings.
