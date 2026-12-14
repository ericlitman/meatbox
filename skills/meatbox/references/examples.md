# Chart kit examples

These synthetic records show the result of each interaction setup. Use the
[creation fields](formats.md#request-creation) for a live submission. Replace every synthetic
identifier, digest and timestamp with real values. The permission example expired an hour
after creation.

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
the file stems. Upload the exact bytes before publishing a request that references them.

## Ask-back

In the [waiting request](examples/ask_back.json), the recipient asks whether averaging hides
an outage. Read the question event ID from the delivery. Quote the reply as one argument.

```sh
meatbox reply sample-ask_back --event question-1 "Yes. Only the daily view shows the outage."
```

Verify that the request returns to `open`. The recipient still needs to choose an interval.

## Staged publication

The [staged request](examples/staged_then_publish.json) has revision 1. In T3, use the returned
`schedule_task` arguments to bind a webhook to the originating thread. Use the returned webhook
URL privately. Substitute the actual staged ID and exact revision in this command.

```sh
meatbox connect t3 --webhook-url "$WEBHOOK_URL" --publish sample-staged_then_publish --revision 1
```

Check the published state. On a revision conflict, fetch the current request and review the
changes before publishing. Keep the same request ID.
