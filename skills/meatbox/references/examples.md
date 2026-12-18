# Meatbox request examples

These are full server `DecisionRequest` records. Start a live submission with the
[creation manifest](../SKILL.md#prepare-a-request) and [fields](formats.md#request-creation).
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
