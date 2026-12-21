# Decision contract

Read requests through `VersionedDecisionRequest`. Schema 1 supports choice, response, artifact,
permission, subset, rank, rate and buildCheck. A client may display a newer schema or an unknown
action. It must block writes until it understands the schema, every required feature and the
action. Only permission can authorize spending. An artifact is a read-only reference.

Pass the original JSON to Rust's `validate_publish` and `validate_answer` before accepting a
write. Use `decode_write` for revision, correction, cancellation and receipt commands so misspelled
fields fail before the state transition. Swift's `ContractCompatibility` checks answers locally.
The Rust validator makes the final decision.

A request keeps its identity across revisions. A stale base revision requires a reload. Keep
drafts private to the account, request and revision. Reuse notes, pins and scores only when both
the item ID and attachment digest match. A cancellation closes the request without an answer.
Answered, cancelled, expired, superseded and handledElsewhere are terminal. A correction to a
non-permission answer keeps the request answered and emits a new event naming the old event in
`supersedesEventId`.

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
