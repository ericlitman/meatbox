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
Meatbox signals only the current answer and records the attempt before dispatch. A delivered
signal is acknowledged after the receipt is durable. A buffered signal remains open as
`transportAccepted`. The resumed workflow must run `meatbox get`, verify the current answer
and event ID, deduplicate effects, and run `meatbox ack <eventId>` to confirm buffered delivery.
Reconcile uncertain attempts after seven days before sending any new signal.

If T3 already has the decision, run
`meatbox cancel <id> --base-revision <n> --reason <text> --handled-elsewhere`.
