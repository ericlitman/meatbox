# Decision contract

Read requests through `VersionedDecisionRequest`. Schema 1 supports choice, response, artifact,
permission, subset, rank, rate and buildCheck. A client may display a newer schema or an unknown
action. It must block writes until it understands the schema, every required feature and the
action. Only permission can authorize spending. An artifact is a read-only reference.

Pass the original JSON to Rust's `validate_publish` and `validate_answer` before accepting a
write. Use `decode_write` for revision, correction, cancellation and receipt commands so misspelled
fields fail before the state transition. Swift's `ContractCompatibility` checks answers locally.
The Rust validator makes the final decision.

Publishing a choice, response, permission, subset, rank, rate or buildCheck requires a
conversation link, unless the return route is standalone. A standalone route has transport
`pollOnly`, an `ownerConsumerId` that does not start with `t3-`, and no
`verifiedConversationLink`. Meatbox uses `presentation.threadUrl` first, then a valid
`returnRoute.verifiedConversationLink`. A canonical T3 route can exceed the presentation
limit of 2048 bytes. Missing links produce `missing_conversation_link` at
`/presentation/threadUrl`. An artifact can publish without a link. Older unlinked decisions
still accept answers and corrections. On revision, an omitted or null `presentation.threadUrl`
inherits the previous link. An explicit replacement takes precedence.

`InteractionSpec::Unknown` remains readable and syncable. Its write check still rejects the
action with `unsupported_action` at `/interaction/kind`. The publish check skips unknown
actions so it does not add `missing_conversation_link`.

An owner can send `POST /v1/requests/{id}/conversation` with `{}` for a published card.
The server returns `{"threadUrl":"…"}` immediately for an existing link. Otherwise it starts
a read-only discussion in the mapped T3 project or uses scratch for an unmapped project.
The thread starts in T3's `approval-required` mode.
Ambiguous mappings and unavailable recorded projects fail. The server saves the link as
navigation metadata and syncs it without changing the revision, timestamp, content digest,
answer or return route.

An owner can send `GET /v1/t3/grant` to check the server's own T3 grant. The server connects to
T3 Code with it and returns `{"status":"…"}`. The status is `connected`, `t3_not_connected`
without a grant, `t3_reconnect` for an expired, revoked or unreadable grant, or `t3_offline` when
T3 Code does not respond. The conversation call uses the last three as error codes.

A request keeps its identity across revisions. A stale base revision requires a reload. Keep
drafts private to the account, request and revision. Reuse notes, pins and scores only when both
the item ID and attachment digest match. A cancellation closes the request without an answer.
Answered, cancelled, expired, superseded and handledElsewhere are terminal. A correction to a
non-permission answer keeps the request answered and emits a new event naming the old event in
`supersedesEventId`.

An owner asks back with `POST /v1/requests/{id}/clarifications`. On a before/after pair the body can
carry `marks`, and then `text` can be empty. Each mark has a unique `number` from 1, the
`attachmentId` and `attachmentDigest` of an image in the pair, a nonblank `note` and exactly one of
`point` or `box`. Coordinates run from 0 to 1 from the top left of the image after EXIF rotation, and
a box stays inside the image. A stale `baseRevision` returns 409 `stale_revision`. Otherwise bad
marks return 422 `validation_failed`, with `outdated_image` when the digest does not match the
current image and `invalid_mark` for anything else. Marks belong to the revision they were made on.

The publisher answers a question with `POST /v1/requests/{id}/clarifications/{event}/reply`, or with
`replyToEventId` on a revision, where `changeSummary` is the reply. Both take optional `markAnswers`,
an array of `{number, text}`. A number that the question did not send returns 422 `validation_failed`
with `unknown_mark`. A question takes one reply. A second returns 409 `not_waiting`. Any unanswered
question of an open or waiting request takes a reply, and the request is `open` afterwards.
`GET /v1/requests/{id}` returns `markAnswers` in the top-level `clarifications` and leaves them out
of the copy inside `request`, so that a 0.1.10 CLI can send that copy back in a revision. Sync and the
revision history keep them in the request.

The same clarifications call takes two owner actions. Both use the caller's idempotency key.

- `{"baseRevision":n,"stopWaiting":true}` opens a waiting request again at the same revision and
  queues no alert. The question stays unanswered. On an open request that has a question it changes
  nothing and succeeds. It takes no `text`, `marks`, `anchors` or `goBackTo`. A 0.1.10 server returns
  409 `not_open`.
- `goBackTo` with a `text` asks for the After images of an earlier published revision. Another number
  returns 422 `invalid_version`. The stored question event and the entry in `clarifications` carry
  `goBackTo` and `afterDigests`, outside `question`. A revision that replies to it must have exactly
  those After digests. Other images return 422 `wrong_version` with the expected `afterDigests`.

An answer retires the pending events of questions that nobody answered.

Use one idempotency key per logical submission and one event ID per event. Reuse those IDs for
retries. Only the owner consumer in the event's conversation can acknowledge its event ID.
Repeated acknowledgements from that owner have no further effect.

On macOS, `swift test --filter contractFixtures` runs the Rust example against the same
[synthetic cases](../fixtures/synthetic/contract/v1/manifest.json) Swift decodes. To inspect the
write rejections for a newer action, run this command from the repository root.

```sh
cargo run -q -p meatbox-core --example contract_roundtrip -- 2026-06-10T12:00:00Z \
  < fixtures/synthetic/contract/v1/compatibility-future.json
```

## Live inbox alerts

Owners send `POST /v1/sync/wait` with a stable `connectionId`, the current inbox `cursor`,
`seenSeq`, optional `configVersion` and `waitSeconds` from 0 to 25. Set `seenSeq` to the cursor
after the initial refresh. Advance it only for returned publications, including those owned
by APNs. Keep it across retries and snapshot resets. Each wait connects the credential for
the wait duration plus 15 seconds. A log change, configuration change or unseen publication
ends the wait early. Refresh the inbox after every reply, including an idle one.

The reply lists current `publications` in sequence order. Each has `accountId`, `requestId`,
`revision`, `eventSeq`, `updatedAt` and `owner`. An `apns` publication needs no local alert.
For an `app` publication, `remainingMs` gives the time left on the credential's delayed push.
Without active push service the app owns the alert and there is no deadline.

A push queued while connected waits 20 seconds. Later waits cannot extend that delay.
The app syncs the card, waits up to eight seconds for the summary and thumbnail, and checks
the current card and notification policy before presenting. With two seconds or less
left, it leaves delivery to APNs. After adding the alert or determining the card is obsolete
or suppressed, it sends `POST /v1/sync/handled` with `eventSeqs` to cancel only those pushes
for this credential. A lost acknowledgement can result in a duplicate.

A new connection ID releases the preceding connection's delayed pushes.
`DELETE /v1/sync/wait?connectionId=…` releases only the matching connection and its pushes.
Pushes queued while disconnected go out immediately.

## Background brief downloads

An iOS alert push carries `aps.content-available: 1` with `aps.mutable-content: 1`. iOS can wake
the app to sync and download the HTML briefs of cards waiting for an answer. A download that iOS
cuts short resumes from its partial file on a later sync. A macOS alert omits both keys.

## Clearing settled alerts

Answering, cancelling, superseding, handling elsewhere, asking for a clarification and automatic
expiry queue a clearing push for the other registered devices. The settlement caller is excluded.
Clears are intent-gated, so staged cancellations, answer corrections, cancellations of a card that
is already waiting for a reply and muted reference artifacts do not queue one. A queued alert is
removed before its settlement clear is queued. A newer open revision removes an older clear.

The server persists an expired open or waiting-for-reply card as `expired`, retires its pending
events, records the revision in `cursor_log` and updates the actionable badge. A clear has exactly
`aps.badge` and `aps.content-available: 1` plus the account, card, revision, event sequence and
updated timestamp. It has no `alert`, `sound` or `mutable-content`. APNs receives
`apns-push-type: alert`, because the payload sets the badge, with `apns-priority: 5` and the same
`apns-collapse-id` as the alert. `apns-expiration: 0` stops APNs from storing a clear for an offline
device, where it could replace the stored alert for another card.

Alerts and clears share one per-card in-flight claim. An in-flight clear finishes before a newer
open alert and an in-flight alert cannot remove a subsequent clear.

iOS reconciles delivered alerts after a warm suspended background wake and after a cold no-scene
launch. APNs cannot delete a delivered alert directly. iOS can delay or skip background wakes
and does not wake a force-quit app. A device that is offline misses the clear. Opening Meatbox
always reconciles the active account. A wake syncs only the active account, so an alert for
another account stays until you switch to it.
