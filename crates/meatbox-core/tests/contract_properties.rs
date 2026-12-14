use meatbox_core::*;
use serde_json::{json, Value};

fn row(file: &str, index: usize) -> Value {
    let path = format!(
        "{}/../../fixtures/synthetic/contract/v1/{file}",
        env!("CARGO_MANIFEST_DIR")
    );
    let rows: Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    rows[index].clone()
}
fn inbox(index: usize) -> Value {
    row("mixed-inbox.json", index)["request"].clone()
}
fn now() -> Timestamp {
    "2026-06-10T12:00:00Z".parse().unwrap()
}
fn codes(issues: &[ValidationIssue]) -> Vec<&str> {
    issues.iter().map(|issue| issue.code).collect()
}
fn resealed(raw: Value) -> Value {
    let mut request: DecisionRequest = serde_json::from_value(raw).unwrap();
    request.revision.content_digest = canonical_content_digest(&request).unwrap();
    json!(request)
}

#[tear_pbt::test]
fn round_trip_and_digest(seed: u8, copy: String) {
    let mut raw = inbox(usize::from(seed % 8));
    raw["presentation"]["title"] = json!(copy);
    let request: DecisionRequest = serde_json::from_value(raw.clone()).unwrap();
    assert_eq!(json!(request), raw);
    let reversed = raw.as_object().unwrap().clone().into_iter().rev().collect();
    let mut other = Value::Object(reversed);
    assert_eq!(canonical_json(&raw), canonical_json(&other));
    other["presentation"]["provenance"] = json!(copy);
    other["returnRoute"]["routeRevision"] = json!(seed);
    let second = serde_json::from_value(other).unwrap();
    assert_eq!(
        canonical_content_digest(&request),
        canonical_content_digest(&second)
    );
}

#[tear_pbt::test]
fn old_client(seed: u32, action: String) {
    let mut raw = inbox(3);
    let code = match seed % 3 {
        0 => {
            raw["schemaVersion"] = json!(seed.max(2));
            "unsupported_schema_version"
        }
        1 => {
            raw["requiredFeatures"] = json!([action]);
            "unsupported_feature"
        }
        _ => {
            raw["interaction"] =
                json!({"kind":format!("new-{action}"),"summary":null,"more":[action,seed]});
            "unsupported_action"
        }
    };
    let envelope: VersionedDecisionRequest = serde_json::from_value(raw.clone()).unwrap();
    assert_eq!(json!(envelope), raw);
    assert_eq!(envelope.check_write_support()[0].code, code);
    if code == "unsupported_action" {
        assert!(matches!(
            envelope,
            VersionedEnvelope::Supported(DecisionRequest {
                interaction: InteractionSpec::Unknown(_),
                ..
            })
        ));
    }
    raw["schemaVersion"] = json!(0);
    assert!(serde_json::from_value::<VersionedDecisionRequest>(raw).is_err());
    assert!(serde_json::from_value::<InteractionSpec>(
        json!({"kind":"permission","action":action})
    )
    .is_err());
}

#[tear_pbt::test]
fn grant_isolation(quantity: u32, seed: bool) {
    let mut raw = inbox(3);
    raw["interaction"]["quantity"] = json!(quantity);
    raw["authority"]["kind"] = json!(if seed {
        "advisoryDecision"
    } else {
        "informational"
    });
    raw["authority"]["explicitProjectConfirmed"] = json!(false);
    let issues = validate_publish(&raw, now());
    assert!(issues.iter().any(|issue| issue.code == "invalid_authority"));
    assert!(issues
        .iter()
        .any(|issue| issue.code == "project_not_confirmed"));
    let mut choice = inbox(0);
    choice["authority"]["kind"] = json!("explicitGrant");
    assert!(validate_publish(&choice, now())
        .iter()
        .any(|i| i.code == "invalid_authority"));
}

#[tear_pbt::test]
fn terminal_and_receipts(seed: u8, other: u64) {
    let mut request: DecisionRequest = serde_json::from_value(inbox(0)).unwrap();
    request.revision.state = [
        RequestState::Answered,
        RequestState::Cancelled,
        RequestState::Expired,
        RequestState::Superseded,
        RequestState::HandledElsewhere,
    ][usize::from(seed % 5)];
    let original = request.clone();
    let command = CancellationRequest {
        request_id: request.identity.request_id.clone(),
        base_revision: 1,
        reason: "cancel".into(),
    };
    assert_eq!(
        request.cancel(&command, now()).unwrap_err()[0].code,
        "already_terminal"
    );
    assert_eq!(request, original);
    let mut event = EventEnvelope {
        event_id: "one".parse().unwrap(),
        owner_consumer_id: request.return_route.owner_consumer_id,
        conversation_id: request.identity.conversation_id,
        supersedes_event_id: None,
        delivery: DeliveryState::Saved,
        payload: EventPayload::Cancellation(command),
    };
    let mut ack = EventAcknowledgement {
        event_id: event.event_id.clone(),
        owner_consumer_id: event.owner_consumer_id.clone(),
        conversation_id: event.conversation_id.clone(),
    };
    if seed.is_multiple_of(2) {
        ack.owner_consumer_id = other.to_string().parse().unwrap()
    } else {
        ack.conversation_id = other.to_string().parse().unwrap()
    }
    assert_eq!(
        event.acknowledge(&ack).unwrap_err().code,
        "consumer_ownership_mismatch"
    );
    assert_eq!(event.delivery, DeliveryState::Saved);
}

#[tear_pbt::test]
fn blind_and_stale(seed: u8) {
    let mut request: DecisionRequest =
        serde_json::from_value(inbox(5 + usize::from(seed % 2))).unwrap();
    let index = usize::from(seed % 4);
    let attachment = &mut request.evidence.attachments[index];
    attachment.blind_safe = false;
    let Availability::Present(media) = &attachment.availability else {
        unreachable!()
    };
    let item = ItemDraft {
        item_id: attachment.id.as_str().into(),
        attachment_digest: media.digest.clone(),
        note: None,
        pins: vec![],
        viewport: None,
        playhead_ms: None,
        rating_draft: None,
    };
    for (i, other) in request.evidence.attachments.iter().enumerate() {
        let Availability::Present(bytes) = &other.availability else {
            unreachable!()
        };
        assert_eq!(item.is_stale(&bytes.digest), i != index);
    }
    assert!(request
        .validate(now())
        .iter()
        .any(|i| i.code == "unsafe_blind_evidence"));
}

#[tear_pbt::test]
fn exact_scalars(n: i64, seed: u32) {
    let text = format!("{n}.0");
    if let Some(scaled) = n.checked_mul(10) {
        let value = text.parse::<DecimalAmount>().unwrap();
        assert_eq!(value.unscaled(), scaled);
        assert_eq!(value.to_string(), text);
        assert_eq!(value, n.to_string().parse().unwrap());
    } else {
        assert!(text.parse::<DecimalAmount>().is_err())
    }
    let time = format!("2024-02-29T23:59:59.{:09}Z", seed % 1_000_000_000);
    let stamp = time.parse::<Timestamp>().unwrap();
    assert_eq!(stamp.to_string().parse::<Timestamp>().unwrap(), stamp);
    for bad in ["-0", "-0.00", "+5", ".5", "5.", "007", "1e3", " 8"] {
        assert!(bad.parse::<DecimalAmount>().is_err())
    }
    for bad in [
        "2023-02-29T23:59:59Z",
        "2024-02-29T23:59:60Z",
        "2024-02-29T23:59:59.Z",
        "2024-02-29T23:59:59.1234567890Z",
        "2024-02-29T23:59:59+00:00",
    ] {
        assert!(bad.parse::<Timestamp>().is_err())
    }
}

#[test]
fn approval_requires_passing_checks() {
    let fixture = row("build-check.json", 0);
    for status in ["untouched", "later"] {
        let mut submission = fixture["submissions"][0].clone();
        submission["answer"]["checks"][0]["result"] = json!(status);
        let issues = validate_answer(&fixture["request"], &submission, now());
        assert_eq!(codes(&issues), ["failed_check"]);
    }
}

#[test]
fn rating_all_requires_every_item() {
    let fixture = row("rate-independent-clips.json", 0);
    let mut request = fixture["request"].clone();
    request["interaction"]["completion"] = json!("all");
    let request = resealed(request);
    let mut empty = fixture["submissions"][0].clone();
    empty["answer"]["result"]["ratings"] = json!([]);
    for submission in [&fixture["submissions"][0], &empty] {
        let issues = validate_answer(&request, submission, now());
        assert_eq!(codes(&issues), ["invalid_answer"]);
    }
}

#[test]
fn cancelled_artifact_stays_valid() {
    let mut request: DecisionRequest = serde_json::from_value(inbox(2)).unwrap();
    let command = CancellationRequest {
        request_id: request.identity.request_id.clone(),
        base_revision: request.revision.revision,
        reason: "Withdrawn".into(),
    };
    request.cancel(&command, now()).unwrap();
    assert_eq!(request.validate(now()), vec![]);
}

#[test]
fn answered_unknown_action_reads_but_rejects_writes() {
    let mut raw = row("compatibility-future.json", 2)["request"].clone();
    raw["revision"]["state"] = json!("answered");
    raw["outcome"] = json!({
        "kind": "answered",
        "eventId": "signed",
        "answeredAt": "2026-06-10T10:00:00Z",
        "submission": {
            "requestId": "record",
            "baseRevision": 1,
            "idempotencyKey": "sign",
            "answer": {"kind": "signature", "releases": ["r1"], "count": 2}
        }
    });
    let envelope: VersionedDecisionRequest = serde_json::from_value(raw.clone()).unwrap();
    assert_eq!(json!(envelope), raw);
    assert_eq!(
        codes(&validate_publish(&raw, now())),
        ["unsupported_action"]
    );
}

#[test]
fn empty_request_lists_only_on_requests() {
    let fixture = row("lifecycle-events-and-drafts.json", 0);
    let mut request = inbox(0);
    request["requiredFeatures"] = json!([]);
    request["clarifications"] = json!([]);
    assert_eq!(validate_publish(&request, now()), vec![]);
    let mut update = fixture["update"].clone();
    update["replacement"]["requiredFeatures"] = json!([]);
    update["replacement"]["clarifications"] = json!([]);
    assert!(decode_write::<RevisionUpdate>(&update).is_ok());
    let mut cancel = fixture["cancellation"].clone();
    cancel["clarifications"] = json!([]);
    let issues = decode_write::<CancellationRequest>(&cancel).unwrap_err();
    assert_eq!(codes(&issues), ["unknown_field"]);
}

#[test]
fn positional_arrays_are_not_wire_objects() {
    let cancel = &row("lifecycle-events-and-drafts.json", 0)["cancellation"];
    let positional = json!([
        cancel["requestId"],
        cancel["baseRevision"],
        cancel["reason"]
    ]);
    let issues = decode_write::<CancellationRequest>(&positional).unwrap_err();
    assert_eq!(codes(&issues), ["invalid_payload"]);
    let mut request = inbox(0);
    let identity = request["identity"].as_object().unwrap().values().cloned();
    request["identity"] = Value::Array(identity.collect());
    assert_eq!(
        codes(&validate_publish(&request, now())),
        ["invalid_payload"]
    );
}

#[test]
fn choice_scopes_are_distinct_text() {
    for scopes in [json!([" "]), json!(["cover", "cover"])] {
        let mut request = inbox(0);
        request["interaction"]["optionalScopes"] = scopes;
        let request = resealed(request);
        assert_eq!(
            codes(&validate_publish(&request, now())),
            ["invalid_scopes"]
        );
    }
}

#[test]
fn corrections_never_reuse_event_ids() {
    let fixture = row("lifecycle-events-and-drafts.json", 1);
    let mut request: DecisionRequest = serde_json::from_value(fixture["request"].clone()).unwrap();
    let correction: AnswerCorrection =
        serde_json::from_value(fixture["correction"].clone()).unwrap();
    let first: EventId = "first".parse().unwrap();
    let second: EventId = "second".parse().unwrap();
    let mut prior = vec![first.clone()];
    request
        .correct(correction.clone(), second.clone(), &prior, now())
        .unwrap();
    prior.push(second.clone());
    let back = AnswerCorrection {
        supersedes_event_id: second,
        ..correction
    };
    let issues = request.correct(back, first, &prior, now()).unwrap_err();
    assert_eq!(codes(&issues), ["correction_conflict"]);
}

#[test]
fn opaque_numbers_round_trip_exactly() {
    let numbers: Value = serde_json::from_str("[18446744073709551617,9007199254740993.0]").unwrap();
    let mut raw = row("compatibility-future.json", 2)["request"].clone();
    raw["interaction"]["scope"] = numbers.clone();
    raw["revision"]["state"] = json!("answered");
    raw["outcome"] = json!({
        "kind": "answered",
        "eventId": "signed",
        "answeredAt": "2026-06-10T10:00:00Z",
        "submission": {
            "requestId": "record",
            "baseRevision": 1,
            "idempotencyKey": "sign",
            "answer": {"kind": "signature", "scope": numbers}
        }
    });
    let envelope: VersionedDecisionRequest = serde_json::from_value(raw.clone()).unwrap();
    assert_eq!(json!(envelope), raw);
    let update = json!({
        "kind": "revisionUpdate",
        "requestId": "record",
        "baseRevision": 1,
        "replacement": raw
    });
    let payload: EventPayload = serde_json::from_value(update.clone()).unwrap();
    assert_eq!(json!(payload), update);
}
