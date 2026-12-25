# Meatbox request examples

## Creation manifests

| Decision | Start with |
| --- | --- |
| Choose a report interval | [Advisory choice](examples/create/advisory_choice.json) |
| Review a phone change | [Before and after](examples/create/before_after.json) |
| Answer marks on a pair | [Marks answer](examples/create/marks_answer.json) |
| Review a phone change without an After | [Pinned before](examples/create/pinned_before.json) |
| Review a phone exception | [Phone and desktop](examples/create/phone_desktop.json) |
| Pick one of two chart designs | [Visual alternatives](examples/create/visual_alternatives.json) |
| Compare data in a themed table | [HTML brief](examples/create/html_brief.json) |
| Authorize a capped print job | [Permission](examples/create/permission.json) |
| Supply customer-facing wording | [Open response](examples/create/open_response.json) |

After `meatbox install`, run these checks from any directory. For a checkout, set `examples`
to the absolute path of its `skills/meatbox/references/examples/create` directory.

```sh
examples="$HOME/.agents/skills/meatbox/references/examples/create"
state=$(mktemp -d)
meatbox check --state-dir "$state" --file "$examples/advisory_choice.json"
meatbox check --state-dir "$state" --file "$examples/before_after.json"
meatbox check --state-dir "$state" --file "$examples/marks_answer.json"
meatbox check --state-dir "$state" --file "$examples/pinned_before.json"
meatbox check --state-dir "$state" --file "$examples/phone_desktop.json"
meatbox check --state-dir "$state" --file "$examples/visual_alternatives.json"
meatbox check --state-dir "$state" --file "$examples/html_brief.json"
meatbox check --state-dir "$state" --file "$examples/permission.json"
meatbox check --state-dir "$state" --file "$examples/open_response.json"
```

The temporary state directory lets you check the synthetic `charts` project offline.
For a live request, replace the sample facts and project. Recompute the executor batch digest
for the actual project ID, inputs, caps and expiry. Submit decisions with
`meatbox ask --file "$examples/advisory_choice.json"` or a grant with
`meatbox request-permission --file "$examples/permission.json"` after adapting the files.
For [HTTP MCP](formats.md#http-mcp), call `prepare_upload` for local files, upload every
`uploadRequired` entry with `curl -fsS -T <file> "<uploadUrl>"`, and replace each attachment
`path` with the returned `availability`. In `comparisons`, replace the `before` and `after`
paths with the returned `sha256:` digests. Reserve `contentText` and `contentBase64` for small inline
content. Keep the attachment IDs and report failures without submitting evidence-dependent
requests.

## Full records

These are full server `DecisionRequest` records. Start a live submission with the
[creation manifests](#creation-manifests) and [fields](formats.md#request-creation).
Replace synthetic identifiers, digests and timestamps. The sample grant expired after an hour.

| Decision | Example |
| --- | --- |
| Choose the interval on a small screen | [Single choice](examples/single_choice.json) |
| Select folders to remeasure | [Multiple selections](examples/multi_select.json) |
| Check a release build | [Approval](examples/approval.json) |
| Authorize two proof sheets | [Permission](examples/permission.json) |
| Choose a chart style | [Visual comparison](examples/visual_comparison.json) |
| Rank variants without revealing the source | [Blinded study](examples/blinded_study.json) |
| Score each chart independently | [Media review](examples/media_review.json) |
| Supply the caption | [Open response](examples/open_response.json) |
| Share the result for reference | [Artifact](examples/artifact.json) |

The media examples use [A](examples/a.svg) and [B](examples/b.svg). The attachment IDs match
the file stems. For local files, put `"path":"a.svg"` or `"path":"b.svg"` on each attachment
in a manifest beside the files. Omit `availability` and let the CLI hash and upload the bytes.

## Ask-back

In the [waiting request](examples/ask_back.json), the recipient asks whether averaging hides
an outage. Read the question event ID from the delivery. Quote the reply as one argument.

```sh
meatbox reply sample-ask_back --event question-1 "Yes. Only the daily view shows the outage."
```

Verify that the request returns to `open`. The recipient still needs to choose an interval.

## Marks

The recipient marks a spot and an area on a before/after pair. `meatbox get` returns this question.

```json
{"requestId":"sample-pair","baseRevision":1,"text":"","marks":[
  {"number":1,"attachmentId":"phone-after","attachmentDigest":"sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","point":{"x":0.38,"y":0.76},"note":"Make the outage day stand out"},
  {"number":2,"attachmentId":"phone-after","attachmentDigest":"sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","box":{"x":0.08,"y":0.2,"width":0.4,"height":0.08},"note":"Say which day was lowest"}
]}
```

Answer with a new pair on the same request. Read the question event ID from the delivery.

```sh
meatbox revise sample-pair --expected-revision 1 --file "$examples/marks_answer.json" \
  --reply-to-event question-1
```

## Staged publication

The [staged request](examples/staged_then_publish.json) has revision 1. In T3, use the returned
`setup.schedule_task` arguments to call `schedule_task` once per conversation. Bind the webhook
to the originating thread and keep its URL private. Use the actual staged ID and revision.

```sh
meatbox connect t3 --webhook-url "$WEBHOOK_URL" --scheduled-task-id "$TASK_ID" \
  --publish sample-staged_then_publish --revision 1
```

Verify `state: "open"`. The conversation now reuses the webhook. A null `deliveryState` is normal
until an answer or clarification creates an event. On a revision conflict, fetch the same request
and review the changes before publishing.
