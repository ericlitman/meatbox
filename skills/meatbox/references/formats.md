# Schema 1

The [examples](examples.md) are complete `DecisionRequest` records. Copy the relevant content
into a new submission. Let the service assign identity, timestamps and authority. Omit absent
optional fields. A question mark below marks an optional field and stays out of JSON.

## HTTP MCP

For `check` and `ask`, pass `context: { environmentId, threadId, projectId? }` and
`manifest: { presentation, evidence, interaction, expiresAt? }`. Use `project` for the
Meatbox slug. Add `idempotencyKey` to `ask`. For permissions, name the project and set
`explicitProjectConfirmed` in the manifest. For each attachment include exactly one of
`contentText` (UTF-8), `contentBase64` (standard base64) or an authorized `availability`.
Optional `digest` and `byteSize` must match the bytes. The encoded request must fit in 8 MiB.
Use the CLI for local paths and larger uploads.

## Request creation

For `--file`, start with `presentation`, `evidence` and `interaction`. Put `expiresAt` at the
top level. See the [creation manifest](../SKILL.md#prepare-a-request). The CLI adds routing,
mode and an idempotency key. Use `-p <slug>` to set or override `project`. A matching manifest
project is fine. For a grant, confirm the project with `--explicit-project` or supply the slug
directly with `--explicit-project <slug>`.

For `check`, `ask`, `ready` and `revise`, put `path` on a local attachment or inside its
`availability`. Paths resolve relative to the manifest, or the working directory for stdin.
The CLI supplies `availability.kind` (`present`), SHA-256 `digest`, `byteSize` and `mediaType`.
It rejects a mismatched digest and strips local paths before upload. For a study, copy each
digest from `check` into the corresponding item's `attachmentDigest`.

`POST /v1/requests` takes `mode` (`publish` or `staged`), `idempotencyKey`, `presentation`,
`evidence`, `interaction`, `project?`, `explicitProjectConfirmed?`, `conversationId?`,
`standaloneOwnerId?`, `returnRoute?`, `expiresAt?` and `requiredFeatures?`.
Use the same idempotency key for the same submission. Change it when the content changes.
Publish a staged revision with `POST /v1/requests/{id}/publish` and `{revision, returnRoute?}`.

## Complete record

| Field | Contents |
| --- | --- |
| schemaVersion | Integer 1 |
| requiredFeatures? | Omit or use an empty array |
| identity | requestId, workspaceId, projectId, conversationId |
| revision | revision, state, receivedAt, updatedAt, expiresAt?, contentDigest, changeSummary?, invalidatedIds? |
| presentation | question, projectDisplay, title?, summary?, lead?, context?, sources?[], ifWrong?, toUndo?, provenance?, threadUrl? |
| evidence | attachments[], declaredItemCount? |
| authority | recipientId, publisherId, kind, explicitProjectConfirmed |
| returnRoute | routeRevision, ownerConsumerId, transport, verifiedConversationLink? |
| interaction | kind and the fields below |
| clarifications? | Array of {question, reply?}. Question has requestId, baseRevision, text. Reply has questionEventId, text. |
| outcome? | Terminal kind. For answered, include eventId, answeredAt and submission. |

IDs are nonempty strings of printable ASCII without spaces. Use UTC timestamps ending in `Z`
and digests of the form `sha256:` followed by 64 lowercase hex digits. Revisions start at 1.
Supply a change summary on later revisions. The core computes the canonical content digest.
The optional [originating thread link](../SKILL.md#return-to-the-originating-thread) is
navigation metadata. It does not affect the schema 1 content digest.
States are `staged`, `open`, `waitingForReply`, `reference`, `answered`, `cancelled`, `expired`,
`superseded` and `handledElsewhere`. The last five are terminal.
Transport is `webhook`, `outboundConsumer` or `pollOnly`. Historical records can contain
`t3Thread`. A T3 thread uses the canonical link `t3-thread://v2/<environment>/<thread>`
and owner `t3-` plus the lowercase SHA-256 hex digest of the link. Connect webhooks need
a URL. Outbound consumers omit it. The server uses a verified binding for the current
route version. A T3 wake has exactly these fields.

```json
{
  "account": "acct_demo",
  "requestId": "req_demo",
  "eventId": "evt_demo",
  "threadUrl": "t3-thread://v2/env/thread"
}
```

Call `get` with the original context, request ID and event ID for `event.delivery` and,
when present, `event.messageId`, `event.runId` and `event.holdReason`. The authenticated
REST equivalent is `GET /v1/events/{eventId}`. Fetch the answer through Meatbox.
A scheduled webhook deduplicates on `{{body.eventId}}`. An outbound wake queues the same
four fields with fixed instructions and a stable message key.

An attachment has `id`, `mediaType`, `accessibleDescription`, `blindSafe`, `availability`,
`label?`, `asOf?`, `widthPx?`, `heightPx?` and `durationMs?`. Use
`{"kind":"present","digest":…,"byteSize":…}` for supplied bytes or
`{"kind":"missing","reason":…}` for an unavailable attachment. Only reference present media.
Use unique IDs. Match each study item's digest to the uploaded bytes. For blind studies strip
identifying metadata and labels from the bytes and description before setting `blindSafe`.

## Interaction fields

Use `advisoryDecision` authority except where specified. Arrays use `[]` below.

- **choice** requires `choices[]` (at least two), `allowCustomResponse`, `optionalScopes[]`.
  Optional fields are `recommendedChoiceId`, `wrapUpChoiceId` and `noteRequired`. Each choice has `id`, `label`,
  `effect`, `attachmentIds[]` and optional `nonBindingEstimate` with `priceRange?`,
  `timeEstimate?` and `tradeoff?`.
- **response** accepts `promptHint?`, `suggestedNextSteps?[]` and `allowWrapUp?`.
- **artifact** takes `whatChanged`, `sourceSummary?`, informational authority and reference state.
- **permission** requires `explicitGrant`, explicit project confirmation and an expiry. Include
  `action`, `executorId`, `batchId`, `batchRevision`, `batchDigest`, `payer`, `vendor`, `unit`,
  positive `quantity`, nonempty `immutableInputs[]`, `perItemCap?`, `totalCap`, `feesIncluded`,
  `maxRetries` and `refusalOutcome`. Money uses a three-letter uppercase `currency` and a
  nonnegative decimal string `amount`. Preserve the exact scale.
- **subset** takes `measurementTime`, `baseline`, `target`, `maximumGain`, `maximumIsUpperBound`,
  `sharedBlocksNote?`, `exclusions?[]`, `permittedAction` (`recheck`) and `items[]`. Items have
  `id`, `paths[]`, `estimatedGain`, `survives`, `recovery`. Use a decimal string `value` and
  matching `unit` for every quantity.
- **rank** and **rate** share `sourceRevision`, `blind`, `completion` (`all` or `allowEarlyStop`)
  and `permittedExceptions[]`. A study item has `id`, `displayLabel`, `attachmentId` and
  `attachmentDigest`. Rank adds `allowNoPreference` and `sets[]` of `id` and `variants[]`
  with at least two study items. Rate adds `allowNegativeSkip`, study `items[]` and
  `scale[]` with at least two entries of `id`, `label` and `meaning`.
- **buildCheck** takes `requiredBuild`, `checks[]` of `id` and `label`, and
  `previousLaterFromBuild?`.

## HTML briefs

Unstyled HTML briefs (no `<style>`, stylesheet `<link>`, or inline `style` attribute) receive host
CSS variables, `color-scheme`, `:where(:root)` defaults (`background-color: var(--card)` and
`color: var(--ink)`), and the semantic base stylesheet automatically across attached, dark and light
surfaces. Styled HTML briefs stay untouched on WebKit’s canvas unless `<head>` includes a
`meatbox-theme` meta tag:

- `<meta name="meatbox-theme" content="tokens">` injects `@layer meatbox-tokens` with host
  variables, `color-scheme`, and `:where(:root)` canvas and ink defaults, without
  `@layer meatbox-base`.
- `<meta name="meatbox-theme" content="tokens base">` injects both `@layer meatbox-tokens` and
  `@layer meatbox-base` (semantic layout for `.kpi-row`, `.kpi`, `.compare-table`, `.status`,
  timelines, and controls).

Keywords are ASCII case-insensitive and whitespace-separated; Meatbox reads the first matching
`<meta>` in `<head>` and ignores missing, empty, or unknown values. `meatbox-tokens` and
`meatbox-base` are reserved host layer names. Because Meatbox prepends its stylesheet before author
styles, both unlayered author CSS and author `@layer` blocks override host defaults.

Set full-viewport background overrides on `html` rather than only `body`. If an opted-in brief sets
a literal color or redefines a color token, pair both background and foreground so text remains
legible on every surface, for example `html { background: #181a1f; color: #f5f7fa; }`.

## CLI forms

```text
meatbox example <kind>
meatbox check --file <path|-> [-p <project>]
meatbox reply <request-id> --event <question-event-id> <text>
meatbox connect t3 --publish <id> --revision <n> --challenge
meatbox connect t3 --publish <id> --revision <n> --scheduled-task-id <task> \
  (--nonce <nonce> | --webhook-url <url>)
meatbox connect t3 [--webhook-url <url>] [--conversation <id>] [--publish <id> --revision <n>] [--handoff <conversation-id>]
meatbox listen [--project <project>] [--conversation <id>] [--exec <cmd...> | --jsonl] [--lease-seconds <n>] [--once]
```

For choices, repeat `--choice ID:LABEL[:EFFECT]`. If omitted, the effect defaults to the label.
Use `--recommend ID` for one choice. Repeat `--scope LABEL` for add-ons. Labels appear verbatim.
Use `--if-wrong` for consequences and `--to-undo` for reversal instructions.
With a file, put these in `presentation.ifWrong` and `presentation.toUndo`.
Each source has `kind` (`issue` or `pullRequest`), `label`, optional `title` and an HTTPS `url`.
Repeat `--issue 'LABEL|TITLE|URL'` or `--pr 'LABEL|URL'` to append links to a request,
including one read from a file. Either flag accepts an optional title.
Use `--note-required` to require a nonblank `note` with `selectedChoiceId`. An allowed
`customResponse` stands alone. Use `meatbox answer <request-id> --choice d --note 'Keep weekends.'`.

Choice and response answers may include an ordered `attachments` array. Each entry contains
`digest` (`sha256:` plus 64 lowercase hex digits), `filename`, `mediaType` and `byteSize`.
The limit is 100 MiB per file. Files cannot replace required notes or response text.
Inspect `outcome.submission.answer.attachments` in `get` or `payload.submission.answer.attachments`
on an answer event. An answer wake can include `attachments` at the top level. Check the current
answer before downloading because a correction may have replaced the files.

```sh
meatbox download <request-id> --out <directory>
meatbox download <request-id> <digest> [--out <file-or-directory>] [--force]
```

With one digest the default destination is the current directory. Use `--force` to replace
existing files. Meatbox verifies SHA-256 and byte size before installing each file. The JSON
result contains `requestId`, the answer's `eventId` and `files`, with the attachment fields,
`path` and `verified: true`. A filename longer than 255 bytes is shortened to fit, keeping its
extension. Before you apply or acknowledge, check that `eventId` matches the answer event from
`meatbox get`.

For a grant from flags, `--executor ID`, `--batch-id ID`, `--batch-revision N` and
`--batch-digest sha256:<hex>`, the digest of the executor batch manifest, are required. Write
each cap as `CURRENCY:AMOUNT`, such as `USD:6.00`. A grant requires `--expires-at <RFC3339>`
with the exact expiry in the hashed manifest. Other requests can use `--expires-in <seconds>`.

Use `--owner` to reuse a standalone consumer. Use `--poll` to return immediately or `--wait`
to block for the first event. In T3, follow the [return setup](../SKILL.md#in-a-t3-thread)
once per conversation. `publish --webhook-url` on a T3 conversation runs only in the owning
thread. If submission status is unknown, the error carries `idempotencyKey`. If a step fails
after the server created the request, the error also carries `requestId`. Retry with
`--idempotency-key <key>` and the same arguments to reconcile.

## HTTPS and enrollment

`meatbox setup inspect` returns a proposed HTTPS URL, backend, visibility and reuse flag.
After consent, `meatbox setup https --approve <url> --account-id <id> --key <server-key>
--current <old-url>` applies a conditional Serve update and checks the pinned identity.
`meatbox endpoint-migrate <url>` uses the saved owner profile. An authenticated move includes
`expectedPublicUrl`, `migrationSeq`, `toEndpoint` and `ttlSeconds`. Clients verify a fresh
32-byte challenge before sending credentials to a signed destination.

The linked server installer uses `meatbox setup server --version 0.1.0 --approve <url>
--installation-id <id> --claim-key=<public-key>`. Only the public signed claim and service
status may leave the host. The Mac signs the claim, credential ID and SHA-256 token hash.

For a publisher, set `MEATBOX_STATE_DIR` to a private directory. Run `meatbox setup publisher
--url <https-url> --account-id <id> --key <server-key> --environment-id <environment>`.
Add `--workflow` in a different directory for a dedicated workflow publisher. Keep the CLI
running while approving the eight-character code and project list. Preserve existing profiles.

## Workflow waits

```json
{"t3Workflow":{"runId":"run-demo","waitName":"decision/release",
 "environmentId":"env-demo","waitSchema":["requestId","eventId"]}}
```

Use this field in a creation manifest. The listener checks the local T3 home, saved route,
publisher and current answer. `meatbox listen --t3-workflow --t3-mcp-grant <private-file>`
uses a local authenticated T3 delivery grant instead of the CLI. The MCP operation is
`t3_workflow` with `action` set to `signal`, `runId`, `wait`, `signalId` equal to the
event ID, and `value` containing `requestId` and `eventId`. Never include the grant in a prompt.
