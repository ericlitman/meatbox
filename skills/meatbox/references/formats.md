# Schema 1

## Card links

`openUrl` is `https://meatbox.app/request#account=<account>&id=<request>`.
`cardUrl` is `meatbox://request?account=<account>&id=<request>` for native handoff.
Both contain percent-encoded identifiers. Use the returned URLs as supplied.

| Interface | Top-level fields on each receipt or detail | Fields on each item in `requests` |
| --- | --- | --- |
| CLI | `ask`, `ready`, `request-permission`, `publish`, `revise`, `get` | `list`, `search` |
| HTTP MCP | `ask`, `revise`, `connect_return_route`, `get` in `structuredContent` | — |
| REST | `POST /v1/requests`, `POST /v1/requests/{id}/publish`, `POST /v1/requests/{id}/revisions`, `GET /v1/requests/{id}` | `GET /v1/requests`, `GET /v1/search` |

Staged requests also have links. Share only a published card, using its `openUrl` in a
Markdown link. Keep raw `req_*` IDs and `cardUrl` out of human-facing text. Retrieve the
links later with authenticated `get`.

## Request creation

Start with a [creation manifest](examples.md). Supply `presentation` and `interaction`.
Omit absent optional fields. The server assigns identity, revision and authority. A question mark in a field list marks an optional field and stays out of JSON.

- In `presentation.question`, name the decision. Give the most useful fact in `lead` and
  the background in `context`. Keep `context` short. Use Markdown paragraphs, `#` headings
  or lists starting with `-` or `1.`. Avoid one long block. Rust warns with
  `unstructured_context` when the visible text of `context`, which excludes named-link
  destinations, exceeds 240 Unicode scalar values without structure. Put multi-item breakdowns,
  tables and long context in an [HTML brief](#html-briefs).
  Name each destination with a Markdown link in `context` or attached Markdown, such as
  `[the design thread](t3-thread://v2/env/thread)`. Any absolute app URL scheme works. A
  `t3-thread://` link opens in T3 Code and falls back to the hosted thread page. A bare URL or
  raw ID in `question`, `lead`, `summary` or `context` produces a warning.
  Use `sources` for issues and pull requests. Break longer summaries into paragraphs, headings
  or lists. Rust warns when a trimmed summary exceeds 240 Unicode scalar values without
  structure or a distinct lead or context. The Swift reader counts grapheme clusters.
- In `interaction`, choose a [wire kind](#interaction-fields). Make each `effect` describe
  what changes. Use `recommendedChoiceId` when one outcome best fits the evidence.
- For consequential actions, supply `presentation.ifWrong` and `presentation.toUndo`.
  If an action is irreversible, say which costs or changes remain. A refusal describes what
  happens if permission is denied. A grant needs a named project, explicit confirmation and
  a future `expiresAt` matching the executor batch.
- Omit `evidence` when there are no files or `comparisons` holds every image. Otherwise give
  each file in `evidence.attachments` a stable `id`, a human-readable `label` and an
  `accessibleDescription` of what it shows.

Successful CLI and MCP checks and authoring receipts include advisory `warnings` with
`code`, a JSON Pointer `path`, `message` and `fix`. A clean result has `warnings: []`.
Warnings leave validation, publication and content digests unchanged. A valid CLI check
exits 0 even with warnings. Fix blocking `issues` first.

### Local files and flags

Use `-p <slug>` to override the manifest project. Confirm a grant with `--explicit-project`
or name the project directly with `--explicit-project <slug>`.

On `check`, `ask`, `ready`, `request-permission` and `revise`, use `--lead` and `--context`
to override manifest text. Use a creation manifest for overrides. Full-record checks preserve
the submitted content. On `ask` and `request-permission` without a file, pass `--if-wrong`
and `--to-undo`. With `--file`, put both fields in `presentation`.

Put `path` on a local attachment or inside `availability`. Paths resolve relative to the
manifest, or the working directory for stdin. The CLI supplies `availability.kind` (`present`),
SHA-256 `digest`, `byteSize` and `mediaType`. It rejects a mismatched digest and strips local
paths before upload. For a study, copy each digest from `check` into the item's `attachmentDigest`.

The CLI appends all `--attach` files, then all `--brief` files, after manifest evidence.
Flag paths resolve from the working directory. Repeat `--attach-label` and
`--attach-description` in that order across the appended files. Each list starts at the first
appended file. Use the manifest to skip a position. Extra labels or descriptions are errors.
`--brief` sets `text/html` even without a suffix. Local HTML defaults to
`{"desktopPreferred":false,"allowedFocusIds":[]}` in `webBrief`. To send source as plain
text, use `--attach` with `--html-source`. This conflicts with `--brief` and explicit `webBrief`.

## HTTP MCP

For `check`, `ask` and `revise`, pass `context: { environmentId, threadId, projectId? }` and
the creation `manifest`. The context project ID is the T3 project that the thread is in. Use
`project` for the card's Meatbox project, which can be
[another connected project](t3.md#file-under-another-project). For permissions, name it
explicitly and set `manifest.explicitProjectConfirmed` to true on creation and revision. Add
`idempotencyKey` to `ask`. Check writes no request or blob.

Send `id`, `mediaType`, `accessibleDescription` and `blindSafe` for each attachment, plus
exactly one of `contentText` (UTF-8), `contentBase64` (standard base64) or `availability`.
Optional `digest` and `byteSize` must match the bytes. The encoded request must fit in 8 MiB.

Call `prepare_upload` with `context`, optional `project`, and distinct-digest `files` entries
of `{digest, byteSize, mediaType}`. Its response contains `resolvedProjectId` and `uploads[]`
with `status`, optional `uploadUrl`, `expiresAt` and `availability`. Upload each
`uploadRequired` file with `curl -fsS -T <file> "<uploadUrl>"`, then use the returned
`availability` in one or more attachments. URLs last ten minutes, accept one exact digest and
size, and are single-use. `alreadyPresent` entries have no upload URL. A failed upload or
missing evidence must be reported without submitting a request that depends on it.
Missing evidence returns `missing_blob` with `missingAttachments` naming the attachment ID,
digest and byte size.

For `revise`, pass `requestId`, the current `baseRevision` and a complete replacement
manifest with `changeSummary`, `presentation`, `evidence` and `interaction`. Include
`expiresAt` and `invalidatedIds` if they still apply. While waiting for clarification,
pass `replyToEventId` and answer the question in `changeSummary`. Answer [marks](#marks) in
`markAnswers`. An unanswered question still takes a reply after the person stops waiting and the
request is `open` again. Fetch the latest revision
after a stale response. A staged revision stays private. Use its new revision and setup
details to connect the return route. The CLI equivalent is
`meatbox revise <id> --expected-revision <n> --file update.json [--reply-to-event <id>]`.

`cancel` closes a `staged`, `open`, `waitingForReply` or `reference` request and records
`cancelled` by default. Pass the original `context`, `requestId`, the current `baseRevision` and
a nonblank `reason`. Optionally pass `replacementRequestId` to mark the request `superseded`
with an owned replacement in the same thread and project, or set `handledElsewhere` to true
when the decision was made outside Meatbox. Do not combine `replacementRequestId` with
`handledElsewhere: true`. Cancelling retires pending delivery events and leaves staged
requests unpublished. Fetch the latest revision with `get` after a `stale_revision` response.
The CLI equivalent is
`meatbox cancel <id> --base-revision <n> --reason <text> [--replacement <id> | --handled-elsewhere]`.

`updates` takes only `context` and returns `{account, threadLink, updates}`. `updates` holds this
thread's events that wait for acknowledgement, oldest first. Each one has `requestId`, `eventId`,
`ownerConsumerId`, `conversationId`, `delivery`, `payload` and, when present, `holdReason`,
`messageId` and `runId`. Call `get` for the full card. The CLI equivalent is `meatbox updates`,
which lists the cards that this thread asked with the CLI.

## HTTP requests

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
| clarifications? | Array of {question, reply?}. Question has requestId, baseRevision, text, [marks?](#marks). Reply has questionEventId, text, [markAnswers?](#marks). |
| outcome? | Terminal kind. For answered, include eventId, answeredAt and submission. |

IDs are nonempty strings of printable ASCII without spaces. Use UTC timestamps ending in `Z`
and digests of the form `sha256:` followed by 64 lowercase hex digits. Revisions start at 1.
Supply a change summary on later revisions. The core computes the canonical content digest.
Set the [originating conversation](delivery.md#conversation-link) with `presentation.threadUrl`
or a verified conversation link on the return route.
The link does not affect the schema 1 content digest. Replace example links before publishing.
An `artifact` or a standalone `pollOnly` request may omit the link. For headless `meatbox ready`
reports, **Talk it through** can start a T3 discussion on demand and save the link.
States are `staged`, `open`, `waitingForReply`, `reference`, `answered`, `cancelled`, `expired`,
`superseded` and `handledElsewhere`. The last five are terminal.
Transport is `webhook`, `outboundConsumer` or `pollOnly`. Historical records can contain
`t3Thread`. A T3 thread uses the canonical link `t3-thread://v2/<environment>/<thread>`
and owner `t3-` plus the lowercase SHA-256 hex digest of the link. Connect webhooks need
a URL. Outbound consumers omit it. The server uses a verified binding for the current
route version. The body that Meatbox posts to a T3 webhook has exactly these fields. The
message in the thread shows none of them.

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
message as the webhook task, with a stable message key.

An attachment has `id`, `mediaType`, `accessibleDescription`, `blindSafe`, `availability`,
`label?`, `asOf?`, `widthPx?`, `heightPx?`, `durationMs?`, `peaks?`,
`transcriptAttachmentId?` and [`webBrief?`](#html-briefs). Use
`{"kind":"present","digest":…,"byteSize":…}` for supplied bytes or
`{"kind":"missing","reason":…}` for an unavailable attachment. Use present media
for ordinary choices. Use unique IDs. Match each study item's digest to the uploaded bytes.
For blind studies, strip identifying metadata and labels from the bytes and description
before setting `blindSafe`.

## Interaction fields

Use `advisoryDecision` authority except where specified. Arrays use `[]` below.

- **choice** requires `choices[]` (at least two), `allowCustomResponse`, `optionalScopes[]`.
  `optionalScopes[]` holds optional additions to a choice.
  Optional fields are `recommendedChoiceId`, `wrapUpChoiceId`, `noteRequired` and
  [`comparisonManifest`](#visual-evidence). Each choice has `id`, `label`, `effect`,
  `attachmentIds?[]`, `requiresFullCoverage?` and optional `nonBindingEstimate` with `priceRange?`,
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
  matching `unit` for every quantity. A subset permits only a recheck.
- **rank** and **rate** share `sourceRevision`, `blind`, `completion` (`all` or `allowEarlyStop`)
  and `permittedExceptions[]`. A study item has `id`, `displayLabel`, `attachmentId` and
  `attachmentDigest`. Rank adds `allowNoPreference` and `sets[]` of `id` and `variants[]`
  with at least two study items. Rate adds `allowNegativeSkip`, study `items[]` and
  `scale[]` with at least two entries of `id`, `label` and `meaning`.
- **buildCheck** takes `requiredBuild`, `checks[]` of `id` and `label`, and
  `previousLaterFromBuild?` and `appLinkUrl?`.

## Visual evidence

For before/after images, prefer the concise `comparisons` form, with one entry per pair. In a CLI manifest use
`{"name":"Phone","before":"phone-weekly.png","after":"phone-daily.png","changes":"Daily labels expose the outage."}`.
Relative paths start at the manifest's folder.
In MCP, upload each file with `prepare_upload`, then use its returned digests in the same four fields.

```json
{"comparisons":[{"name":"Phone","before":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","after":"sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","changes":"Daily labels expose the outage."}]}
```

Meatbox derives attachment IDs, labels, descriptions, dimensions, `declaredItemCount` and
`comparisonManifest`. `check` rejects an attachment that repeats an image from a pair.
There is no layout option. Use the full `comparisonManifest` form for
exceptions or missing sides.

For competing designs, give each choice a name and point its `attachmentIds` at its images.
For exceptions or missing sides, use `interaction.comparisonManifest.pairs`. Each pair has a unique
`id`, a `name`, `beforeAttachmentId`, `afterAttachmentId` and `isException`. Explain an
exception in `exceptionSummary`. The reader initially shows exceptional or missing pairs
when any exist. Include every expected pair in `evidence.declaredItemCount`.

Publication allows missing comparison sources. Omit an unavailable side's ID or declare
its attachment as missing with a reason. A declared count can exceed the supplied pairs.
Set `requiresFullCoverage: true` on approval and leave rejection unrestricted.
For that approval, Rust checks that every pair has present sources on both sides and that
the pair count matches `declaredItemCount` when supplied. Exceptions still need both sides.
Swift also requires a nonempty set of pairs and available, decodable images. Use PNGs for
screenshots. See the [phone and desktop example](examples/create/phone_desktop.json).

## Marks

A question about a before/after pair can carry `marks`. Each mark has `number`, `attachmentId`,
`attachmentDigest`, `note` and either `point` (`x`, `y`) or `box` (`x`, `y`, `width`, `height`).
Coordinates run from 0 to 1 from the top left of the image as displayed, after EXIF rotation.
`text` can be empty when there are marks. A question without marks has no `marks` field.
The server refuses a mark on an image that changed with `outdated_image`, and any other bad mark
with `invalid_mark`. Blind studies take no marks.

Answer marks with `markAnswers`, an array of `{number, text}`, in the `revise` manifest or in
`reply`. Each `number` is a mark that the question sent, at most once. You can leave marks out. The
server refuses any other number with `unknown_mark`. In `get`, read the answers from the top-level
`clarifications[].reply.markAnswers`. The copy inside `request` leaves them out. See how to
[answer marks](delivery.md#answer-marks).

## HTML briefs

Attach self-contained UTF-8 HTML as `text/html`. Put a viewport declaration in `<head>`.
Keep answer controls native. iOS renders HTML briefs directly, inline and full screen.
Images with `http`, `file` or relative addresses cannot load and fail `check`. HTTPS images pass
with a warning. Embedded images must be complete base64 PNG, JPEG or WebP, and other `data:`
images fail `check`. Attach evidence images as files and use `comparisons` for pairs.
On Mac, `webBrief.minimumWidthPt` sizes desktop inspection in points. Set `desktopPreferred`
to true for a desktop review. A focus proposal must match an entry in `allowedFocusIds`
exactly. Use `[]` without focus proposals. See the [themed table](examples/create/comparison.html).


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

Keywords are ASCII case-insensitive and whitespace-separated. Meatbox reads the first matching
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

`meatbox example` prints a [complete record](#complete-record). A decision written entirely as
flags:

```sh
meatbox ask -p demo --thread-url "$THREAD_URL" --question 'How often should we report?' \
  --choice 'd:Daily:Send a report each day' --choice 'w:Weekly:Send one every Friday' \
  --recommend d --scope 'Include charts' --note-required \
  --issue 'DEMO-12|Report cadence|https://example.com/issues/12' \
  --pr 'demo/charts#42|https://example.com/pull/42' \
  --if-wrong 'Weekly reports could hide a one-day outage.' \
  --to-undo 'Change the schedule in Settings.'
```

Set `THREAD_URL` to the originating conversation, or omit the flag in a verified T3 thread.

For choices, repeat `--choice ID:LABEL[:EFFECT]`. If omitted, the effect defaults to the label.
Use `--recommend ID` for one choice. Repeat `--scope LABEL` for add-ons. Labels appear verbatim.
Each source has `kind` (`issue` or `pullRequest`), `label`, optional `title` and an HTTPS `url`.
Repeat `--issue 'LABEL|TITLE|URL'` or `--pr 'LABEL|URL'` to append links to a request,
including one read from a file. Either flag accepts an optional title.
Use `--note-required` to require a nonblank `note` with `selectedChoiceId`. An allowed
`customResponse` stands alone. Use `meatbox answer <request-id> --choice d --note 'Keep weekends.'`.
Repeat `--compare 'NAME|BEFORE|AFTER|CHANGES'` for local before/after files. Use
`meatbox example before_after` (or `comparisons`) for the concise form.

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
to block for the first event. In T3, follow the [return setup](t3.md#connect-a-staged-request)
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

The linked server installer uses `meatbox setup server --approve <url> --installation-id <id>
--claim-key=<public-key>`. Only the public signed claim and service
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

To signal a channel instead of a single wait, add `channel` to `t3Workflow`:

```json
{"t3Workflow":{"runId":"run-demo","waitName":"decision/release",
 "environmentId":"env-demo","waitSchema":["requestId","eventId"],"acceptsQuestions":true,
 "channel":{"workflow":"release-review","name":"release/run-demo"}}}
```

`workflow` is the T3 workflow's name and `name` is the channel its waits open with. `runId` and
`waitName` stay required and, with the channel, identify the card's route in Meatbox. T3 receives
`--workflow` and `--channel` instead of `--run` and `--wait`. The delivery grant call sends
`workflow` and `channel` instead of `runId` and `wait`. T3 also keeps a signal for a mistyped
channel or an ended run, so `transportAccepted` does not prove that a run will receive it.

Set `"acceptsQuestions": true` in `t3Workflow` to signal unanswered clarification questions too.
It requires `channel`, because each question and the answer need a separate wait. The default is
`false`, and then questions send no signal. The value is fixed for each route. Set it only when
the receiver handles a signal that is not an answer.

Each entry of the top-level `clarifications` array from `meatbox get` has a `questionEventId`.
Entries in `request.clarifications` do not.
