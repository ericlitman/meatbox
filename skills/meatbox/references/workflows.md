# Resume a T3 workflow

Use a separate state directory and request a workflow publisher with `meatbox setup publisher
--workflow`. Supply the public parameters in
[HTTPS and enrollment](formats.md#https-and-enrollment). Approve the workflow environment and
projects on the Mac. Run these commands from the same state directory on the workflow host.

```sh
meatbox ask --thread-url "$THREAD_URL" --question 'Which build should the preview group test?' \
  --harness t3-workflow --run-id run-demo \
  --wait-name decision/release --environment-id env-demo --wait-schema requestId,eventId
meatbox listen --t3-workflow
```

Declare a structured wait for `requestId` and `eventId`. A `T3.ask` choice wait is incompatible.
See [workflow waits](formats.md#workflow-waits) for the manifest field and the delivery grant.
Meatbox signals the current answer and records the attempt before dispatch. A delivered
signal is acknowledged after the receipt is durable. A buffered signal remains open as
`transportAccepted`. The resumed workflow must run `meatbox get`, verify the current answer
and event ID, deduplicate effects, and run `meatbox ack <eventId>` to confirm buffered delivery.

If the route sets [`acceptsQuestions`](formats.md#workflow-waits), a signal can also carry a
question. Run `meatbox get <requestId>` and compare the signal's `eventId` with
`outcome.eventId` and `clarifications[].questionEventId`. For a question without a `reply`:

1. Run `meatbox ack <eventId>`.
2. Run `meatbox reply <requestId> --event <eventId> <text>`.
3. Open the next wait under a new step name, such as `decision/2`, on the route's channel.

Stop waiting after the answer. T3 refuses a step name that the run already used, so every wait
for the card, including the first, opens with the same channel and its own name:

```ts
yield* T3.wait(`decision/${round}`, { returns: Signal, channel });
```

Give each run or card its own channel, for example one that contains the run ID. T3 keeps a
signal sent between waits for the next wait on the channel. That signal stays
`transportAccepted` until `meatbox ack`.

The person can [stop waiting](delivery.md#stop-waiting) before you reply. The request is then `open`
and the question still takes your reply.

A question that already has a reply needs no `ack`. After `reply`, a repeated `ack` is refused
as superseded.

Reconcile uncertain attempts after seven days before sending any new signal.

If T3 already has the decision, run
`meatbox cancel <id> --base-revision <n> --reason <text> --handled-elsewhere`.
