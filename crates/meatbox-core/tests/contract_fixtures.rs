use meatbox_core::*;
use serde::{de::DeserializeOwned, Serialize};
use serde_json::{json, Value};

fn fixture(name: &str) -> Value {
    let filename = format!(
        "{}/../../fixtures/synthetic/contract/v1/{name}",
        env!("CARGO_MANIFEST_DIR")
    );
    serde_json::from_slice(&std::fs::read(filename).unwrap()).unwrap()
}
fn round_trip<T: DeserializeOwned + Serialize>(raw: &Value) -> T {
    let decoded = decode_write::<T>(raw).unwrap();
    assert_eq!(&json!(decoded), raw);
    decoded
}
fn codes(issues: Vec<ValidationIssue>) -> Value {
    json!(issues
        .iter()
        .map(|issue| {
            assert!(
                issue.path.starts_with('/') && !issue.fix.is_empty() && !issue.message.is_empty()
            );
            issue.code
        })
        .collect::<Vec<_>>())
}
#[test]
fn manifest() {
    let manifest = fixture("manifest.json");
    let now = round_trip(&manifest["now"]);
    for entry in manifest["files"].as_array().unwrap() {
        let name = entry["file"].as_str().unwrap();
        let rows = fixture(name);
        let expected = entry["expected"].as_array().unwrap();
        assert_eq!(rows.as_array().unwrap().len(), expected.len());
        for (row, want) in rows.as_array().unwrap().iter().zip(expected) {
            let raw = &row["request"];
            let envelope: VersionedDecisionRequest = serde_json::from_value(raw.clone()).unwrap();
            assert_eq!(
                codes(validate_publish(raw, now)),
                want["publish"],
                "{name} {}",
                raw["identity"]["requestId"]
            );
            assert_eq!(
                codes(envelope.check_write_support()),
                want["support"],
                "{name}"
            );
            if want["publish"] != json!(["unknown_field"]) {
                assert_eq!(json!(envelope), *raw, "{name}");
            }
            if let VersionedEnvelope::Supported(request) = envelope {
                if let Some(digest) = canonical_content_digest(&request) {
                    assert_eq!(digest, request.revision.content_digest);
                }
                lifecycle(row, want, request, now);
            }
            let answers = row["submissions"].as_array().unwrap();
            assert_eq!(answers.len(), want["answers"].as_array().unwrap().len());
            for (i, value) in answers.iter().enumerate() {
                round_trip::<AnswerSubmission>(value);
                assert_eq!(
                    codes(validate_answer(raw, value, now)),
                    want["answers"][i],
                    "{name}"
                );
            }
        }
    }
}

fn lifecycle(row: &Value, want: &Value, mut request: DecisionRequest, now: Timestamp) {
    if let Some(raw) = row.get("event") {
        let mut event: EventEnvelope = round_trip(raw);
        if let Some(acks) = row["acks"].as_array() {
            for (i, raw) in acks.iter().enumerate() {
                let ack = round_trip(raw);
                let result = event.acknowledge(&ack);
                assert_eq!(
                    codes(result.err().into_iter().collect()),
                    want["ackCodes"][i]
                );
                assert_eq!(event.delivery, DeliveryState::Acknowledged);
            }
        }
    }
    if let Some(raw) = row.get("update") {
        let update: RevisionUpdate = round_trip(raw);
        let mut inherited = request.clone();
        inherited.presentation.thread_url = Some("https://example.invalid/origin".parse().unwrap());
        let mut missing = update.clone();
        missing.replacement.presentation.thread_url = None;
        let mut invalid = missing.clone();
        invalid.replacement.revision.revision = 0;
        let before = inherited.clone();
        assert!(inherited.revise(invalid, now).is_err());
        assert_eq!(inherited, before);
        inherited.revise(missing, now).unwrap();
        assert_eq!(
            inherited.presentation.thread_url,
            before.presentation.thread_url
        );
        let mut revised = request.clone();
        revised.revise(update.clone(), now).unwrap();
        assert_eq!(revised, update.replacement);
        assert_eq!(
            codes(revised.revise(update, now).unwrap_err()),
            want["stale"]
        );
        let cancel = round_trip(&row["cancellation"]);
        request.cancel(&cancel, now).unwrap();
        assert_eq!(request.outcome, Some(TerminalOutcome::Cancelled));
        assert_eq!(
            codes(request.cancel(&cancel, now).unwrap_err()),
            want["cancelAgain"]
        );
    }
    if let Some(raw) = row.get("correction") {
        let correction: AnswerCorrection = round_trip(raw);
        let old = correction.supersedes_event_id.clone();
        let prior = std::slice::from_ref(&old);
        request.presentation.thread_url = None;
        request.return_route.verified_conversation_link = None;
        let event = request.correct(correction, "corrected".parse().unwrap(), prior, now);
        if let Ok(event) = &event {
            assert_eq!(event.supersedes_event_id, Some(old));
            assert_eq!(event.event_id.as_str(), "corrected");
            assert_eq!(
                event.owner_consumer_id,
                request.return_route.owner_consumer_id
            );
            assert_eq!(event.conversation_id, request.identity.conversation_id);
            round_trip::<EventEnvelope>(&json!(event));
        }
        assert_eq!(codes(event.err().unwrap_or_default()), want["correction"]);
    }
    if let Some(raw) = row.get("draft") {
        let draft: DraftState = round_trip(raw);
        assert_ne!(draft.viewed_item_id, draft.selected_choice_id);
        assert_eq!(
            draft.items[0].is_stale(&round_trip(&row["replacementDigest"])),
            want["staleDraft"]
        );
    }
}
