use meatbox_core::*;
use serde_json::{json, Value};

fn fixture(file: &str) -> Value {
    let path = format!(
        "{}/../../fixtures/synthetic/contract/v1/{file}",
        env!("CARGO_MANIFEST_DIR")
    );
    serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap()
}
fn row(file: &str, index: usize) -> Value {
    fixture(file)[index].clone()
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
    let without_link = serde_json::from_value(raw.clone()).unwrap();
    raw["presentation"]["threadUrl"] = json!(format!("t3-thread://v2/env/thread-{seed}"));
    let request: DecisionRequest = serde_json::from_value(raw.clone()).unwrap();
    assert_eq!(
        canonical_content_digest(&request),
        canonical_content_digest(&without_link)
    );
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

#[test]
fn thread_links_are_validated_on_decode() {
    let vectors = fixture("thread-urls.json");
    let mut raw = inbox(0);
    let long = json!(format!("https://example.invalid/{}", "x".repeat(2048)));
    assert!(long.as_str().unwrap().parse::<SourceUrl>().is_ok());
    for link in vectors["invalid"].as_array().unwrap().iter().chain([&long]) {
        raw["presentation"]["threadUrl"] = link.clone();
        assert!(
            serde_json::from_value::<DecisionRequest>(raw.clone()).is_err(),
            "{link}"
        );
    }
    for link in vectors["valid"].as_array().unwrap() {
        raw["presentation"]["threadUrl"] = link.clone();
        assert!(validate_publish(&raw, now()).is_empty(), "{link}");
    }
}

#[test]
fn canonical_t3_routes_are_not_capped_like_presentation_links() {
    let thread = "t".repeat(2048);
    let route = ThreadUrl::t3_route("env", &thread).unwrap();
    assert!(route.len() > 2048);
    assert!(ThreadUrl::is_t3(&route));
    assert!(route.parse::<ThreadUrl>().is_err());
    let mut raw = inbox(0);
    for (link, valid) in [
        (route.as_str(), true),
        ("https://example.invalid/thread", true),
        ("t3://thread/env", true),
        ("https://user@example.invalid/thread", false),
        ("t3://user:pass@thread/env", false),
        ("t3://", false),
        ("https:///path", false),
        ("https://example.invalid/a b", false),
        ("https://example.invalid/%xx", false),
        ("t3-thread://v2/env/..", false),
        ("file:///etc", false),
    ] {
        raw["returnRoute"]["verifiedConversationLink"] = json!(link);
        for transport in ["outboundConsumer", "pollOnly"] {
            raw["returnRoute"]["transport"] = json!(transport);
            let issues = validate_publish(&raw, now());
            if valid {
                assert!(issues.is_empty(), "{transport} {link}");
            } else {
                assert_eq!(
                    codes(&issues),
                    ["missing_conversation_link"],
                    "{transport} {link}"
                );
            }
        }
    }
    raw["presentation"]["threadUrl"] = json!("https://example.invalid/origin");
    assert_eq!(
        checked_request(&raw, now()).unwrap().conversation_link(),
        Some("https://example.invalid/origin")
    );
}

#[test]
fn publish_requires_a_link_only_for_known_decisions() {
    for row in fixture("mixed-inbox.json").as_array().unwrap() {
        let mut raw = row["request"].clone();
        raw["returnRoute"]
            .as_object_mut()
            .unwrap()
            .remove("verifiedConversationLink");
        raw["presentation"]
            .as_object_mut()
            .unwrap()
            .remove("threadUrl");
        for (transport, owner, standalone) in [
            ("pollOnly", "worker", true),
            ("pollOnly", "t3-worker", false),
            ("outboundConsumer", "worker", false),
            ("webhook", "worker", false),
            ("t3Thread", "worker", false),
        ] {
            raw["returnRoute"]["transport"] = json!(transport);
            raw["returnRoute"]["ownerConsumerId"] = json!(owner);
            let issues = validate_publish(&raw, now());
            if standalone || raw["interaction"]["kind"] == "artifact" {
                assert!(issues.is_empty(), "{transport} {owner} {issues:?}");
            } else {
                assert_eq!(
                    codes(&issues),
                    ["missing_conversation_link"],
                    "{transport} {owner}"
                );
                assert_eq!(issues[0].path, "/presentation/threadUrl");
            }
        }
        for answer in row["submissions"].as_array().unwrap() {
            assert_eq!(
                validate_answer(&raw, answer, now()),
                validate_answer(&row["request"], answer, now())
            );
        }
    }
    let mut future = inbox(0);
    future["returnRoute"]
        .as_object_mut()
        .unwrap()
        .remove("verifiedConversationLink");
    future["interaction"] = json!({"kind":"future"});
    assert_eq!(
        codes(&validate_publish(&future, now())),
        ["unsupported_action"]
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
    request["presentation"]["sources"] = json!([]);
    assert_eq!(validate_publish(&request, now()), vec![]);
    request["presentation"]["sourcesExtra"] = json!([]);
    assert_eq!(codes(&validate_publish(&request, now())), ["unknown_field"]);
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

#[test]
fn manifest_coverage_only_blocks_approval() {
    let fixture = row("choice-direction-with-price.json", 0);
    let mut raw = fixture["request"].clone();
    raw["evidence"]["declaredItemCount"] = json!(23);
    raw["evidence"]["attachments"] = inbox(5)["evidence"]["attachments"].clone();
    raw["interaction"]["choices"][0]["requiresFullCoverage"] = json!(true);
    raw["interaction"]["choices"][0]["attachmentIds"] = json!(["A", "B"]);
    let pairs: Vec<_> = (1..=23)
        .map(|i| {
            json!({
                "id":i.to_string(), "name":format!("Frame {i}"), "isException":false,
                "beforeAttachmentId":"A", "afterAttachmentId":"B"
            })
        })
        .collect();
    raw["interaction"]["comparisonManifest"] = json!({"pairs":pairs});
    let approval = &fixture["submissions"][0];
    let mut changes = approval.clone();
    changes["answer"]["selectedChoiceId"] = json!("review");
    changes["answer"]["flaggedPairIds"] = json!(["1"]);
    assert!(validate_answer(&resealed(raw.clone()), approval, now()).is_empty());
    let mut fewer = raw.clone();
    fewer["evidence"]["declaredItemCount"] = json!(22);
    assert_eq!(
        resealed(raw.clone())["revision"]["contentDigest"],
        "sha256:cb37a113434770136c3a8ee93d875e614dc07173478d8f0f2b89a217727ddd67"
    );
    assert_ne!(
        resealed(fewer)["revision"]["contentDigest"],
        resealed(raw.clone())["revision"]["contentDigest"]
    );
    let mut uncovered = raw.clone();
    let interaction = uncovered["interaction"].as_object_mut().unwrap();
    interaction.remove("comparisonManifest");
    let evidence = uncovered["evidence"].as_object_mut().unwrap();
    evidence.remove("declaredItemCount");
    assert_eq!(
        codes(&validate_publish(&resealed(uncovered), now())),
        ["incomplete_baseline"]
    );
    for case in ["count", "absent", "missing", "unknown"] {
        let mut request = raw.clone();
        let pairs = request["interaction"]["comparisonManifest"]["pairs"]
            .as_array_mut()
            .unwrap();
        match case {
            "count" => {
                pairs.pop();
            }
            "absent" => {
                pairs[0]
                    .as_object_mut()
                    .unwrap()
                    .remove("beforeAttachmentId");
            }
            "missing" => {
                request["evidence"]["attachments"][1]["availability"] =
                    json!({"kind":"missing", "reason":"unavailable"})
            }
            _ => pairs[0]["afterAttachmentId"] = json!("gone"),
        }
        let request = resealed(request);
        assert!(validate_publish(&request, now()).is_empty());
        assert_eq!(
            codes(&validate_answer(&request, approval, now())),
            ["incomplete_baseline"]
        );
        assert!(validate_answer(&request, &changes, now()).is_empty());
    }
    for flags in [json!(["1", "1"]), json!(["24"])] {
        changes["answer"]["flaggedPairIds"] = flags;
        assert_eq!(
            codes(&validate_answer(&resealed(raw.clone()), &changes, now())),
            ["invalid_answer"]
        );
    }
}

#[test]
fn annotations_follow_the_candidate_bytes() {
    let fixture = row("choice-direction-with-price.json", 0);
    let mut raw = fixture["request"].clone();
    let media = inbox(5)["evidence"]["attachments"].clone();
    raw["evidence"]["attachments"] = media.clone();
    raw["interaction"]["choices"][0]["attachmentIds"] = json!(["A"]);
    let request = resealed(raw);
    let mut submission = fixture["submissions"][0].clone();
    let answer = &mut submission["answer"];
    answer["pins"] = json!([]);
    answer["candidateNotes"] = json!([]);
    answer["flaggedPairIds"] = json!([]);
    assert_eq!(
        json!(decode_write::<AnswerPayload>(answer).unwrap()),
        *answer
    );
    let digest = &media[0]["availability"]["digest"];
    answer["pins"] = json!([{"number":1,"candidateId":"fast","attachmentId":"A",
        "attachmentDigest":digest,"point":{"x":0.5,"y":0.25},"frameMs":42}]);
    answer["candidateNotes"] =
        json!([{"candidateId":"fast","attachmentDigest":digest,"text":"Keep"}]);
    assert!(validate_answer(&request, &submission, now()).is_empty());
    for (path, value) in [
        ("/pins/0/candidateId", json!("review")),
        (
            "/pins/0/attachmentDigest",
            media[1]["availability"]["digest"].clone(),
        ),
        ("/candidateNotes/0/text", json!(" ")),
        ("/candidateNotes/0/candidateId", json!("unknown")),
        (
            "/candidateNotes/0/attachmentDigest",
            media[1]["availability"]["digest"].clone(),
        ),
    ] {
        let mut wrong = submission.clone();
        *wrong["answer"].pointer_mut(path).unwrap() = value;
        assert_eq!(
            codes(&validate_answer(&request, &wrong, now())),
            ["invalid_answer"]
        );
    }
    let mut unbound = submission.clone();
    let note = unbound["answer"]["candidateNotes"][0]
        .as_object_mut()
        .unwrap();
    note.remove("attachmentDigest");
    assert_eq!(
        codes(&validate_answer(&request, &unbound, now())),
        ["invalid_payload"]
    );
}

#[test]
fn broken_rank_requires_permission_and_reason() {
    let fixture = row("rank-blind-study.json", 0);
    let mut request = fixture["request"].clone();
    let mut submission = fixture["submissions"][0].clone();
    submission["answer"]["result"]["rankings"][0]["preference"] =
        json!({"kind":"broken","reason":"Silent"});
    assert_eq!(
        codes(&validate_answer(&request, &submission, now())),
        ["invalid_answer"]
    );
    request["interaction"]["permittedExceptions"] = json!(["broken"]);
    let request = resealed(request);
    assert!(validate_answer(&request, &submission, now()).is_empty());
    submission["answer"]["result"]["rankings"][0]["preference"]["reason"] = json!(" ");
    assert_eq!(
        codes(&validate_answer(&request, &submission, now())),
        ["invalid_answer"]
    );
}

#[test]
fn study_notes_and_transcripts_are_revision_bound() {
    for file in ["rank-blind-study.json", "rate-independent-clips.json"] {
        let fixture = row(file, 0);
        let mut request = fixture["request"].clone();
        let mut submission = fixture["submissions"][0].clone();
        let mut media = request["evidence"]["attachments"].clone();
        submission["answer"]["itemNotes"] = json!([]);
        assert_eq!(
            json!(decode_write::<AnswerSubmission>(&submission).unwrap()),
            submission
        );
        submission["answer"]["itemNotes"] = json!([{"itemId":media[0]["id"],
            "attachmentDigest":media[0]["availability"]["digest"],"text":"Start","playheadMs":2}]);
        assert!(validate_answer(&request, &submission, now()).is_empty());
        submission["answer"]["itemNotes"][0]["attachmentDigest"] =
            media[1]["availability"]["digest"].clone();
        assert_eq!(
            codes(&validate_answer(&request, &submission, now())),
            ["invalid_answer"]
        );
        let mut transcript = media[0].clone();
        transcript["id"] = json!("script");
        transcript["blindSafe"] = json!(false);
        media.as_array_mut().unwrap().push(transcript);
        media
            .as_array_mut()
            .unwrap()
            .push(json!({"id":"gone","mediaType":"text/plain",
            "accessibleDescription":"Gone","asOf":"2026-06-10T09:01:02Z","blindSafe":true,
            "availability":{"kind":"missing","reason":"unavailable"}}));
        for (id, code) in [
            (json!("script"), "unsafe_blind_evidence"),
            (json!("gone"), "missing_evidence"),
            (media[0]["id"].clone(), "missing_evidence"),
            (json!("absent"), "missing_evidence"),
        ] {
            media[0]["transcriptAttachmentId"] = id;
            request["evidence"]["attachments"] = media.clone();
            assert_eq!(
                codes(&validate_publish(&resealed(request.clone()), now())),
                [code]
            );
        }
    }
}

#[test]
fn canonical_brief_and_transcript() {
    let mut raw = row("rank-blind-study.json", 0)["request"].clone();
    let item = &mut raw["evidence"]["attachments"][2];
    item["webBrief"] = json!({"desktopPreferred":true,"minimumWidthPt":768,
        "mobileSummary":"A/B","allowedFocusIds":["intro"]});
    item["peaks"] = json!([0, 255]);
    item["transcriptAttachmentId"] = json!("A");
    let request = resealed(raw);
    assert!(validate_publish(&request, now()).is_empty());
    assert_eq!(
        request["revision"]["contentDigest"],
        "sha256:2a69943a6d79ca146a22d6c4871f6c54dc456acb586013eb283c373a9d4cd765"
    );
    assert_eq!(
        canonical_digest(&json!({})).as_str(),
        "sha256:44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a"
    );
}

#[test]
fn build_link_requires_scheme_and_host() {
    let mut request = row("build-check.json", 0)["request"].clone();
    for (link, valid) in [
        ("https://testflight.apple.com/join/a", true),
        ("itms-beta://beta.apple.com/a", true),
        ("", false),
        ("http://example.org", false),
        ("https://", false),
        ("itms-beta:///bad", false),
        ("https://a b", false),
        ("https://example.org/%zz", false),
        ("HTTPS://testflight.apple.com/join/a", true),
        ("ITMS-BETA://beta.apple.com/a", true),
        ("https://a@b@example.org", false),
        ("https://user:pass@example.org", false),
        ("https://example.org:+443", false),
        ("https://example.org:", false),
    ] {
        request["interaction"]["appLinkUrl"] = json!(link);
        let issues = validate_publish(&resealed(request.clone()), now());
        if valid {
            assert!(issues.is_empty());
        } else {
            assert_eq!(codes(&issues), ["invalid_app_link"]);
        }
    }
}
