use meatbox_core::*;
use meatbox_harness::*;
use std::collections::HashSet;
use std::io::{self, ErrorKind};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::process::Command;
use std::sync::mpsc;
use std::time::Duration;
use std::{fs, thread};
use tear_pbt::Arbitrary;

fn adapter(t3: bool, owner: u8) -> Box<dyn HarnessAdapter> {
    let id = format!("worker-{owner}");
    if t3 {
        Box::new(T3HarnessAdapter::new(
            id,
            None,
            Some("test".into()),
            Some(format!("https://example.invalid/wake/{owner}")),
        ))
    } else {
        Box::new(StandaloneHarnessAdapter::new(
            Some(id.parse().unwrap()),
            Some(Transport::OutboundConsumer),
            None,
        ))
    }
}

#[tear_pbt::test]
fn harness_handoff_and_delivery_model() {
    tear_pbt::property((bool::arbitrary(), u16::arbitrary()), |_, (t3, steps)| {
        check_harness_handoff_and_delivery_model(t3, steps)
    })
    .suppress_health_check(tear_pbt::HealthCheck::TooSlow)
    .check();
}

fn check_harness_handoff_and_delivery_model(t3: bool, steps: u16) {
    let nonce = StandaloneHarnessAdapter::default()
        .resolve_identity()
        .unwrap();
    let root = std::env::temp_dir().join(nonce.as_str());
    let conversation: ConversationId = "shared".parse().unwrap();
    let request: RequestId = "proof".parse().unwrap();
    let mut owners = [0, 0];
    let mut versions = [1, 1];
    let mut acknowledged = HashSet::new();
    let mut executions = 0;
    let mut expected = 0;
    let accounts: [AccountId; 2] = ["left", "right"].map(|s| s.parse().unwrap());
    for account in &accounts {
        let route = adapter(t3, 0)
            .discover(account.clone(), Some(conversation.clone()))
            .unwrap()
            .into_record();
        let store = AccountStore::open(&root, account.clone()).unwrap();
        assert!(store.route(&conversation).unwrap().is_none());
        store.register(&route).unwrap();
    }

    for step in [2, 1, 0].into_iter().chain(steps.to_le_bytes()) {
        let i = usize::from(step & 1);
        let account = &accounts[i];
        let owner = owners[i];
        let version = versions[i];
        let actor = adapter(t3, owner);
        let store = AccountStore::open(&root, account.clone()).unwrap();
        let route = store.route(&conversation).unwrap().unwrap();
        assert_eq!(route.route_version(), version);
        assert_eq!(
            route.route.owner_consumer_id,
            actor.resolve_identity().unwrap()
        );
        let mut event = AccountEvent {
            account: account.clone(),
            event: EventEnvelope {
                event_id: format!("event-{}", (step >> 2) % 4).parse().unwrap(),
                owner_consumer_id: route.route.owner_consumer_id.clone(),
                conversation_id: conversation.clone(),
                delivery: DeliveryState::Saved,
                supersedes_event_id: None,
                payload: EventPayload::ClarificationQuestion(ClarificationQuestion {
                    request_id: request.clone(),
                    base_revision: 1,
                    text: "private question".into(),
                    marks: None,
                }),
            },
        };
        let event_id = event.event.event_id.clone();
        let key = (i, owner, version, event_id.clone());
        let pending = !acknowledged.contains(&key);
        if step & 16 != 0 {
            let failed = store.deliver(actor.as_ref(), &route, &request, &event, None, |_| {
                Err(io::Error::other("hook failed"))
            });
            assert_eq!(failed.is_err(), pending);
        }
        let receipt = store
            .deliver(actor.as_ref(), &route, &request, &event, None, |wake| {
                executions += 1;
                assert_eq!(wake.event_id, event_id);
                assert_eq!(&wake.account, account);
                assert!(!serde_json::to_string(wake)
                    .unwrap()
                    .contains("private question"));
                Ok(())
            })
            .unwrap();
        assert_eq!(
            receipt.disposition == DeliveryDisposition::Delivered,
            pending
        );
        let reopened = AccountStore::open(&root, account.clone()).unwrap();
        let restarted = reopened
            .deliver(actor.as_ref(), &route, &request, &event, None, |_| {
                executions += 1;
                Ok(())
            })
            .unwrap();
        assert_eq!(
            restarted.disposition == DeliveryDisposition::Delivered,
            pending
        );
        expected += 2 * usize::from(pending);
        assert_eq!(executions, expected);
        let other = AccountStore::open(&root, accounts[1 - i].clone()).unwrap();
        assert_eq!(
            other.acknowledge(&receipt, &mut event).unwrap_err().kind(),
            ErrorKind::InvalidInput
        );
        let mut relabeled = AccountEvent {
            account: accounts[1 - i].clone(),
            event: event.event.clone(),
        };
        assert_eq!(
            other.acknowledge(&receipt, &mut relabeled).unwrap(),
            AckEligibility::StaleOwner
        );
        assert_eq!(event.event.delivery, DeliveryState::Saved);
        if step & 2 == 0 {
            let stale_copy = event.clone();
            assert!(matches!(
                store.acknowledge(&receipt, &mut event).unwrap(),
                AckEligibility::Eligible(_)
            ));
            assert_eq!(event.event.delivery, DeliveryState::Acknowledged);
            acknowledged.insert(key);
            let duplicate = reopened
                .deliver(actor.as_ref(), &route, &request, &stale_copy, None, never)
                .unwrap();
            assert_eq!(duplicate.disposition, DeliveryDisposition::Duplicate);
            continue;
        }

        owners[i] ^= 1;
        versions[i] += 1;
        let next = adapter(t3, owners[i]);
        let target = next
            .discover(account.clone(), Some(conversation.clone()))
            .unwrap()
            .into_record();
        assert!(store.register(&target).is_err());
        let moved = store.handoff(&route, target.clone()).unwrap();
        assert_eq!(moved.route_version(), versions[i]);
        assert!(store.handoff(&route, target).is_err());
        assert!(store
            .deliver(actor.as_ref(), &route, &request, &event, None, |_| panic!(
                "stale delivery"
            ))
            .is_err());
        assert_eq!(
            store.acknowledge(&receipt, &mut event).unwrap(),
            AckEligibility::StaleOwner
        );
        store.retarget(&mut event).unwrap();
        assert_eq!(event.event.event_id, event_id);
        assert_eq!(
            event.event.owner_consumer_id,
            next.resolve_identity().unwrap()
        );
        assert_eq!(
            store.acknowledge(&receipt, &mut event).unwrap(),
            AckEligibility::StaleOwner
        );
        assert_eq!(event.event.delivery, DeliveryState::Saved);
        assert!(actor
            .validate_consumer_ownership(&moved, &event.event)
            .is_err());
        let redelivered = store
            .deliver(next.as_ref(), &moved, &request, &event, None, |_| {
                executions += 1;
                Ok(())
            })
            .unwrap();
        assert_eq!(redelivered.disposition, DeliveryDisposition::Delivered);
        expected += 1;
        assert_eq!(executions, expected);
    }
    fs::remove_dir_all(root).unwrap();
}

fn temp_root() -> PathBuf {
    let nonce = StandaloneHarnessAdapter::default()
        .resolve_identity()
        .unwrap();
    std::env::temp_dir().join(nonce.as_str())
}

fn id<T: std::str::FromStr<Err: std::fmt::Debug>>(value: &str) -> T {
    value.parse().unwrap()
}

fn t3(thread: &str, environment: Option<&str>, webhook: &str) -> T3HarnessAdapter {
    T3HarnessAdapter::new(
        thread.into(),
        None,
        environment.map(Into::into),
        Some(webhook.into()),
    )
}

fn standalone(owner: &str) -> StandaloneHarnessAdapter {
    StandaloneHarnessAdapter::new(Some(id(owner)), Some(Transport::OutboundConsumer), None)
}

fn record(adapter: &dyn HarnessAdapter, account: &str, conversation: &str) -> RouteRecord {
    adapter
        .discover(id(account), Some(id(conversation)))
        .unwrap()
        .into_record()
}

fn event(route: &RouteRecord, event_id: &str, payload: EventPayload) -> AccountEvent {
    AccountEvent {
        account: route.account_scope.clone(),
        event: EventEnvelope {
            event_id: id(event_id),
            owner_consumer_id: route.route.owner_consumer_id.clone(),
            conversation_id: route.conversation_id.clone(),
            delivery: DeliveryState::Saved,
            supersedes_event_id: None,
            payload,
        },
    }
}

fn question(request: &str) -> EventPayload {
    EventPayload::ClarificationQuestion(ClarificationQuestion {
        request_id: id(request),
        base_revision: 1,
        text: "question".into(),
        marks: None,
    })
}

fn sent(log: &mut usize) -> impl FnOnce(&WakeEnvelope) -> io::Result<()> + '_ {
    |_| {
        *log += 1;
        Ok(())
    }
}

fn never(_: &WakeEnvelope) -> io::Result<()> {
    panic!("replayed side effect")
}

#[test]
fn t3_workflow_routes_bind_the_wait_to_its_environment() {
    let route = T3WorkflowRoute {
        run_id: "run-demo".into(),
        wait_name: "decision/release".into(),
        environment_id: "env-demo".into(),
        accepts_questions: false,
        channel: None,
    };
    for value in ["", " leading", "trailing ", "bad\nvalue"] {
        for field in ["runId", "waitName", "environmentId"] {
            let mut raw = serde_json::json!(route);
            raw[field] = value.into();
            let invalid: T3WorkflowRoute = serde_json::from_value(raw).unwrap();
            assert!(invalid.validate().is_err());
        }
    }
    for environment in ["env demo", "é"] {
        let mut invalid = route.clone();
        invalid.environment_id = environment.into();
        assert!(invalid.validate().is_err());
    }
    let adapter = T3WorkflowHarnessAdapter::new(route.clone());
    assert!(!adapter.detect());
    let record = adapter.discover(id("acct"), None).unwrap().into_record();
    record.validate().unwrap();
    assert_eq!(record.route.owner_consumer_id, id("t3-workflow-env-demo"));
    assert_eq!(
        record.conversation_id.as_str(),
        concat!(
            "t3-workflow-",
            "f64844161e5263860b9aa2f8653dc92706024a6b030acd4b677e31be5bc3dbc1"
        )
    );
    let mut other = route.clone();
    other.wait_name = "decision/review".into();
    assert_ne!(route.conversation(), other.conversation());
    let raw = serde_json::json!(record);
    for (field, value) in [
        ("t3Workflow", serde_json::Value::Null),
        ("harnessKind", "standalone".into()),
        ("conversationId", "other".into()),
        ("webhookUrl", "https://example.invalid/wake".into()),
        ("route/ownerConsumerId", "other".into()),
        (
            "route/verifiedConversationLink",
            "t3-thread://v2/env-demo/lane-demo".into(),
        ),
        ("route/transport", "pollOnly".into()),
        ("t3Workflow/runId", "".into()),
        ("t3Workflow/acceptsQuestions", true.into()),
    ] {
        let mut altered = raw.clone();
        if let Some((object, key)) = field.split_once('/') {
            altered[object][key] = value;
        } else {
            altered[field] = value;
        }
        let invalid: RouteRecord = serde_json::from_value(altered).unwrap();
        assert!(invalid.validate().is_err(), "{field}");
    }
}

#[test]
fn delivery_adds_workflow_metadata_only_for_a_saved_workflow() {
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    let workflow = serde_json::json!({
        "environmentId":"env-demo","runId":"run-demo","waitName":"decision/release"
    });
    let adapter = T3WorkflowHarnessAdapter::new(serde_json::from_value(workflow.clone()).unwrap());
    let worker = standalone("worker");
    for (actor, expected) in [
        (&worker as &dyn HarnessAdapter, None),
        (&adapter, Some(&workflow)),
    ] {
        let record = actor.discover(id("acct"), None).unwrap().into_record();
        assert_eq!(serde_json::json!(record).get("t3Workflow"), expected);
        store.register(&record).unwrap();
        let saved = store.route(&record.conversation_id).unwrap().unwrap();
        let fetched = event(&saved, "e1", question("proof"));
        store
            .deliver(actor, &saved, &id("proof"), &fetched, None, |wake| {
                assert_eq!(serde_json::json!(wake).get("t3Workflow"), expected);
                Ok(())
            })
            .unwrap();
    }
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn t3_identity_requires_environment_and_thread() {
    let webhook = "https://example.invalid/wake";
    for environment in [None, Some(""), Some("..")] {
        let adapter = t3("worker", environment, webhook);
        assert!(adapter.resolve_identity().is_err());
        assert!(adapter.discover(id("acct"), None).is_err());
    }
    let left = t3("worker", Some("env-a"), webhook);
    let right = t3("worker", Some("env-b"), webhook);
    let route = record(&left, "acct", "shared");
    let owned = event(&route, "e1", question("proof")).event;
    left.validate_consumer_ownership(&route, &owned).unwrap();
    assert_ne!(
        left.resolve_identity().unwrap(),
        right.resolve_identity().unwrap()
    );
    assert!(right.validate_consumer_ownership(&route, &owned).is_err());
    let mut unlinked = route.clone();
    unlinked.route.verified_conversation_link = None;
    assert!(unlinked.validate().is_err());
    for link in [
        "",
        "t3-thread://v2/env-a",
        "t3-thread://v1/env-a/worker",
        "t3-thread://v2//worker",
        "t3-thread://v2/env-a/work/er",
        "t3-thread://v2/env-a/..",
        "t3-thread://v2/env-a/%2e%2e",
        "t3-thread://v2/env-a/%77orker",
        "t3-thread://v2/env-a/worker%",
        "t3-thread://v2/env-a/wor ker",
    ] {
        let mut malformed = route.clone();
        malformed.route.verified_conversation_link = Some(link.into());
        assert!(malformed.validate().is_err(), "{link}");
    }
    let encoded = record(&t3("a/b%c", Some("env-a"), webhook), "acct", "shared");
    assert_eq!(
        encoded.route.verified_conversation_link.as_deref(),
        Some("t3-thread://v2/env-a/a%2Fb%25c")
    );
    encoded.validate().unwrap();
}

#[test]
fn t3_route_owner_must_match_its_thread_link() {
    let webhook = "https://example.invalid/wake";
    let thread_a = record(&t3("thread-a", Some("env"), webhook), "acct", "c");
    let thread_b = record(&t3("thread-b", Some("env"), webhook), "acct", "c");
    thread_a.validate().unwrap();
    thread_b.validate().unwrap();
    let mut forged = thread_a.clone();
    forged.route.verified_conversation_link = thread_b.route.verified_conversation_link;
    assert!(forged.validate().is_err());
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    assert!(store.register(&forged).is_err());
    assert!(store.route(&id("c")).unwrap().is_none());
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn t3_webhook_binding_spans_accounts_and_rotations() {
    let root = temp_root();
    let left = AccountStore::open(&root, id("left")).unwrap();
    let right = AccountStore::open(&root, id("right")).unwrap();
    let webhook = "https://example.invalid/wake";
    let first = t3("first", Some("env"), webhook);
    let current = record(&first, "left", "one");
    left.register(&current).unwrap();
    let intruder = t3("second", Some("env"), webhook);
    assert_eq!(
        right
            .register(&record(&intruder, "right", "two"))
            .unwrap_err()
            .kind(),
        ErrorKind::AlreadyExists
    );
    let rotated = t3("first", Some("env"), "https://example.invalid/rotated");
    let moved = left
        .handoff(&current, record(&rotated, "left", "one"))
        .unwrap();
    for (store, account) in [(&left, "left"), (&right, "right")] {
        assert_eq!(
            store
                .register(&record(&intruder, account, "three"))
                .unwrap_err()
                .kind(),
            ErrorKind::AlreadyExists
        );
    }
    assert_eq!(
        left.handoff(&moved, record(&intruder, "left", "one"))
            .err()
            .unwrap()
            .kind(),
        ErrorKind::AlreadyExists
    );
    right.register(&record(&first, "right", "two")).unwrap();
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn t3_webhook_binds_to_one_thread() {
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    let webhook = "https://example.invalid/wake";
    let first = t3("first", Some("env"), webhook);
    let current = record(&first, "acct", "one");
    store.register(&current).unwrap();
    for spelling in [webhook, "HTTPS://Example.Invalid:443/wake"] {
        let other = record(&t3("second", Some("env"), spelling), "acct", "two");
        assert_eq!(
            store.register(&other).unwrap_err().kind(),
            ErrorKind::AlreadyExists
        );
        let takeover = record(&t3("second", Some("env"), spelling), "acct", "one");
        assert_eq!(
            store.handoff(&current, takeover).err().unwrap().kind(),
            ErrorKind::AlreadyExists
        );
    }
    store.register(&record(&first, "acct", "two")).unwrap();
    let elsewhere = t3("second", Some("env"), "https://example.invalid/other");
    store
        .handoff(&current, record(&elsewhere, "acct", "one"))
        .unwrap();
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn webhook_targets_must_parse_as_plain_http_urls() {
    let target = |url: &str| {
        StandaloneHarnessAdapter::new(Some(id("owner")), None, Some(url.into()))
            .discover(id("acct"), Some(id("c")))
            .unwrap()
            .into_record()
    };
    for url in [
        "https://example.invalid:not-a-port/wake",
        "https://example.invalid:99999/wake",
        "https://user:secret@example.invalid/wake",
        "https://user@example.invalid/wake",
        "https://example.invalid/wake#fragment",
        "ftp://example.invalid/wake",
        "https://:443/wake",
        "https://exa mple.invalid/wake",
    ] {
        assert!(target(url).validate().is_err(), "{url}");
    }
    target("https://example.invalid:8443/wake?k=v")
        .validate()
        .unwrap();
}

#[test]
fn handoff_proceeds_during_send_and_strands_its_receipt() {
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    let owner = standalone("old");
    let route = record(&owner, "acct", "c");
    store.register(&route).unwrap();
    let next = record(&standalone("new"), "acct", "c");
    let mut wake = event(&route, "e1", question("proof"));
    let receipt = store
        .deliver(&owner, &route, &id("proof"), &wake, None, |_| {
            let (root, route) = (root.clone(), route.clone());
            let (done, finished) = mpsc::channel();
            thread::spawn(move || {
                let result = AccountStore::open(&root, id("acct"))
                    .and_then(|store| store.handoff(&route, next));
                done.send(result).unwrap();
            });
            let moved = finished
                .recv_timeout(Duration::from_secs(5))
                .expect("handoff blocked behind delivery")
                .unwrap();
            assert_eq!(moved.route_version(), 2);
            Ok(())
        })
        .unwrap();
    assert_eq!(receipt.disposition, DeliveryDisposition::Delivered);
    assert_eq!(
        store.acknowledge(&receipt, &mut wake).unwrap(),
        AckEligibility::StaleOwner
    );
    assert_eq!(wake.event.delivery, DeliveryState::Saved);
    assert!(store
        .deliver(&owner, &route, &id("proof"), &wake, None, never)
        .is_err());
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn delivery_callback_can_use_the_store() {
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    let owner = standalone("owner");
    let route = record(&owner, "acct", "first");
    store.register(&route).unwrap();
    let mut sends = 0;
    let earlier = event(&route, "e0", question("proof"));
    let receipt = store
        .deliver(
            &owner,
            &route,
            &id("proof"),
            &earlier,
            None,
            sent(&mut sends),
        )
        .unwrap();
    let wake = event(&route, "e1", question("proof"));
    let later = event(&route, "e2", question("proof"));
    let other = record(&owner, "acct", "second");
    store
        .deliver(&owner, &route, &id("proof"), &wake, None, |_| {
            let (root, other, route) = (root.clone(), other.clone(), route.clone());
            let mut earlier = earlier.clone();
            let (done, finished) = mpsc::channel();
            thread::spawn(move || {
                let result = AccountStore::open(&root, id("acct")).and_then(|store| {
                    store.register(&other)?;
                    let ack = store.acknowledge(&receipt, &mut earlier)?;
                    let nested = store.deliver(
                        &standalone("owner"),
                        &route,
                        &id("proof"),
                        &later,
                        None,
                        |_| Ok(()),
                    )?;
                    Ok((ack, nested.disposition, earlier.event.delivery))
                });
                done.send(result).unwrap();
            });
            let (ack, nested, delivery) = finished
                .recv_timeout(Duration::from_secs(5))
                .expect("store call deadlocked behind delivery")
                .unwrap();
            assert!(matches!(ack, AckEligibility::Eligible(_)));
            assert_eq!(nested, DeliveryDisposition::Delivered);
            assert_eq!(delivery, DeliveryState::Acknowledged);
            Ok(())
        })
        .unwrap();
    assert!(store.route(&id("second")).unwrap() == Some(other));
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn stale_acknowledgements_are_refused_after_handoff() {
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    let request = id("proof");
    let first_owner = standalone("a");
    let v1 = record(&first_owner, "acct", "c");
    store.register(&v1).unwrap();
    let mut sends = 0;
    let mut unmoved = event(&v1, "e1", question("proof"));
    let mut moved = event(&v1, "e2", question("proof"));
    let unmoved_receipt = store
        .deliver(
            &first_owner,
            &v1,
            &request,
            &unmoved,
            None,
            sent(&mut sends),
        )
        .unwrap();
    let moved_receipt = store
        .deliver(&first_owner, &v1, &request, &moved, None, sent(&mut sends))
        .unwrap();
    let v2 = store
        .handoff(&v1, record(&standalone("b"), "acct", "c"))
        .unwrap();
    assert_eq!(
        store.acknowledge(&unmoved_receipt, &mut unmoved).unwrap(),
        AckEligibility::StaleOwner
    );
    store.retarget(&mut moved).unwrap();
    assert_eq!(
        store.acknowledge(&moved_receipt, &mut moved).unwrap(),
        AckEligibility::StaleOwner
    );
    let v3 = store
        .handoff(&v2, record(&first_owner, "acct", "c"))
        .unwrap();
    assert_eq!(v3.route_version(), 3);
    assert_eq!(v3.route.owner_consumer_id, v1.route.owner_consumer_id);
    store.retarget(&mut moved).unwrap();
    assert_eq!(moved.event.owner_consumer_id, v1.route.owner_consumer_id);
    for (receipt, event) in [
        (&unmoved_receipt, &mut unmoved),
        (&moved_receipt, &mut moved),
    ] {
        assert_eq!(
            store.acknowledge(receipt, event).unwrap(),
            AckEligibility::StaleOwner
        );
        assert_eq!(event.event.delivery, DeliveryState::Saved);
    }
    let current = store
        .deliver(&first_owner, &v3, &request, &moved, None, sent(&mut sends))
        .unwrap();
    assert_eq!(current.disposition, DeliveryDisposition::Delivered);
    assert!(matches!(
        store.acknowledge(&current, &mut moved).unwrap(),
        AckEligibility::Eligible(_)
    ));
    assert_eq!(sends, 3);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn clarification_reply_binds_to_its_question() {
    let route = record(&standalone("owner"), "acct", "c");
    let asked = event(&route, "q1", question("proof")).event;
    let reply = event(
        &route,
        "r1",
        EventPayload::ClarificationReply(ClarificationReply {
            question_event_id: id("q1"),
            text: "reply".into(),
            mark_answers: None,
        }),
    )
    .event;
    let request = id("proof");
    let wake = WakeEnvelope::new(&id("acct"), &request, &reply, Some(&asked)).unwrap();
    assert_eq!(wake.event_kind, "clarificationReply");
    assert!(WakeEnvelope::new(&id("acct"), &request, &reply, None).is_err());
    assert!(WakeEnvelope::new(&id("acct"), &id("other"), &reply, Some(&asked)).is_err());
    let other_request = event(&route, "q1", question("other")).event;
    assert!(WakeEnvelope::new(&id("acct"), &request, &reply, Some(&other_request)).is_err());
    let other_question = event(&route, "q2", question("proof")).event;
    assert!(WakeEnvelope::new(&id("acct"), &request, &reply, Some(&other_question)).is_err());
    let mut elsewhere = asked.clone();
    elsewhere.conversation_id = id("elsewhere");
    assert!(WakeEnvelope::new(&id("acct"), &request, &reply, Some(&elsewhere)).is_err());
    let not_a_question = event(&route, "q1", reply.payload.clone()).event;
    assert!(WakeEnvelope::new(&id("acct"), &request, &reply, Some(&not_a_question)).is_err());
}

#[test]
fn wake_names_its_account() {
    let route = record(&standalone("owner"), "-acct", "c");
    let asked = event(&route, "q1", question("proof")).event;
    let wake = WakeEnvelope::new(&id("-acct"), &id("proof"), &asked, None).unwrap();
    assert_eq!(
        wake.next_command,
        ["meatbox", "get", "--account=-acct", "--", "proof"]
    );
    let json = serde_json::to_value(&wake).unwrap();
    assert_eq!(json["account"], "-acct");
}

#[test]
fn failed_sends_and_unacknowledged_wakes_are_sent_again() {
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    let owner = standalone("owner");
    let route = record(&owner, "acct", "c");
    store.register(&route).unwrap();
    let request = id("proof");
    let mut sends = 0;
    let retried = |store: &AccountStore, wake: &AccountEvent, sends: &mut usize| {
        let receipt = store
            .deliver(&owner, &route, &request, wake, None, sent(sends))
            .unwrap();
        assert_eq!(receipt.disposition, DeliveryDisposition::Delivered);
        let restarted = AccountStore::open(&root, id("acct")).unwrap();
        let unacknowledged = restarted
            .deliver(&owner, &route, &request, wake, None, sent(sends))
            .unwrap();
        assert_eq!(unacknowledged.disposition, DeliveryDisposition::Delivered);
        let mut handled = wake.clone();
        assert!(matches!(
            restarted.acknowledge(&receipt, &mut handled).unwrap(),
            AckEligibility::Eligible(_)
        ));
        let repeat = AccountStore::open(&root, id("acct"))
            .unwrap()
            .deliver(&owner, &route, &request, wake, None, never)
            .unwrap();
        assert_eq!(repeat.disposition, DeliveryDisposition::Duplicate);
    };

    let failed_hook = event(&route, "hook", question("proof"));
    store
        .deliver(&owner, &route, &request, &failed_hook, None, |wake| {
            wake.exec(Command::new("sh").args(["-c", "cat >/dev/null; exit 3"]))
        })
        .unwrap_err();
    retried(&store, &failed_hook, &mut sends);

    let unspawned = event(&route, "unspawned", question("proof"));
    store
        .deliver(&owner, &route, &request, &unspawned, None, |wake| {
            wake.exec(&mut Command::new("/nonexistent/meatbox-hook"))
        })
        .unwrap_err();
    retried(&store, &unspawned, &mut sends);

    let crashed = event(&route, "crashed", question("proof"));
    catch_unwind(AssertUnwindSafe(|| {
        store.deliver(&owner, &route, &request, &crashed, None, |_| {
            panic!("process died mid-send")
        })
    }))
    .unwrap_err();
    let reopened = AccountStore::open(&root, id("acct")).unwrap();
    retried(&reopened, &crashed, &mut sends);

    let hooked = event(&route, "hooked", question("proof"));
    let receipt = store
        .deliver(&owner, &route, &request, &hooked, None, |wake| {
            wake.exec(Command::new("sh").args(["-c", "grep -q -- '--account=acct'"]))
        })
        .unwrap();
    assert_eq!(receipt.disposition, DeliveryDisposition::Delivered);
    assert_eq!(sends, 6);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn retarget_after_restart_moves_only_pending_events() {
    let root = temp_root();
    let route = record(&standalone("old"), "acct", "c");
    let mut waiting = event(&route, "e1", question("proof"));
    let mut handled = event(&route, "e2", question("proof"));
    let mut sends = 0;
    {
        let store = AccountStore::open(&root, id("acct")).unwrap();
        store.register(&route).unwrap();
        let receipt = store
            .deliver(
                &standalone("old"),
                &route,
                &id("proof"),
                &handled,
                None,
                sent(&mut sends),
            )
            .unwrap();
        assert!(matches!(
            store.acknowledge(&receipt, &mut handled).unwrap(),
            AckEligibility::Eligible(_)
        ));
        store
            .handoff(&route, record(&standalone("new"), "acct", "c"))
            .unwrap();
    }
    let restarted = AccountStore::open(&root, id("acct")).unwrap();
    let current = restarted.route(&id("c")).unwrap().unwrap();
    restarted.retarget(&mut waiting).unwrap();
    assert_eq!(
        waiting.event.owner_consumer_id,
        current.route.owner_consumer_id
    );
    assert!(restarted.retarget(&mut handled).is_err());
    assert_eq!(
        handled.event.owner_consumer_id,
        route.route.owner_consumer_id
    );
    assert_eq!(handled.event.delivery, DeliveryState::Acknowledged);
    let receipt = restarted
        .deliver(
            &standalone("new"),
            &current,
            &id("proof"),
            &waiting,
            None,
            sent(&mut sends),
        )
        .unwrap();
    assert_eq!(receipt.disposition, DeliveryDisposition::Delivered);
    assert_eq!(sends, 2);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn duplicate_suppression_is_per_conversation() {
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    let owner = standalone("owner");
    let mut sends = 0;
    for conversation in ["first", "second"] {
        let route = record(&owner, "acct", conversation);
        store.register(&route).unwrap();
        let shared = event(&route, "same-event", question("proof"));
        let receipt = store
            .deliver(
                &owner,
                &route,
                &id("proof"),
                &shared,
                None,
                sent(&mut sends),
            )
            .unwrap();
        assert_eq!(receipt.disposition, DeliveryDisposition::Delivered);
    }
    assert_eq!(sends, 2);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn legacy_routes_upgrade_without_inventing_delivery() {
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    let mut route = record(
        &t3("thread", Some("env"), "https://example.invalid/wake"),
        "acct",
        "c",
    );
    store.register(&route).unwrap();
    let path = fs::read_dir(root.join("accounts"))
        .unwrap()
        .next()
        .unwrap()
        .unwrap()
        .path()
        .join("routes.json");
    let mut legacy = serde_json::to_value(&route).unwrap();
    legacy["route"]["transport"] = "t3Thread".into();
    legacy["route"]["routeRevision"] = 4.into();
    route.route.route_revision = 4;
    for has_url in [true, false] {
        if !has_url {
            legacy["webhookUrl"] = serde_json::Value::Null;
        }
        fs::write(&path, serde_json::json!({"routes":[legacy]}).to_string()).unwrap();
        assert!(store.route(&id("c")).unwrap() == has_url.then(|| route.clone()));
    }
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn harness_kind_and_transport_must_agree() {
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    let webhook = "https://example.invalid/wake";
    let adapter = t3("thread", Some("env"), webhook);
    let current = record(&adapter, "acct", "c");
    store.register(&current).unwrap();
    let mut standalone_thread = current.clone();
    standalone_thread.harness_kind = "standalone".into();
    let mut t3_webhook = current.clone();
    t3_webhook.route.transport = Transport::Webhook;
    let mut linked_webhook = record(
        &StandaloneHarnessAdapter::new(Some(id("owner")), None, Some(webhook.into())),
        "acct",
        "c",
    );
    linked_webhook.route.verified_conversation_link =
        current.route.verified_conversation_link.clone();
    let owned = event(&current, "e1", question("proof")).event;
    adapter
        .validate_consumer_ownership(&t3_webhook, &owned)
        .unwrap();
    let mut outbound = current.clone();
    outbound.route.transport = Transport::OutboundConsumer;
    assert!(outbound.validate().is_err());
    outbound.webhook_url = None;
    outbound.validate().unwrap();
    let mut historical = current.clone();
    historical.route.transport = Transport::T3Thread;
    t3_webhook.webhook_url = None;
    let mut forged_owner = current.clone();
    forged_owner.route.owner_consumer_id = id("other");
    let mut forged_link = current.clone();
    forged_link.route.verified_conversation_link = Some("t3-thread://v2/env/%74hread".into());
    for forged in [
        standalone_thread,
        t3_webhook,
        linked_webhook,
        historical,
        forged_owner,
        forged_link,
    ] {
        assert_eq!(
            forged.validate().unwrap_err().kind(),
            ErrorKind::InvalidInput
        );
        let mut fresh = forged.clone();
        fresh.conversation_id = id("other");
        assert_eq!(
            store.register(&fresh).unwrap_err().kind(),
            ErrorKind::InvalidInput
        );
        assert_eq!(
            store.handoff(&current, forged).err().unwrap().kind(),
            ErrorKind::InvalidInput
        );
    }
    assert!(store.route(&id("c")).unwrap() == Some(current));
    assert!(store.route(&id("other")).unwrap().is_none());
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn store_operations_refuse_events_from_another_account() {
    let root = temp_root();
    let left = AccountStore::open(&root, id("left")).unwrap();
    let right = AccountStore::open(&root, id("right")).unwrap();
    let owner = standalone("owner");
    let left_route = record(&owner, "left", "c");
    let right_route = record(&owner, "right", "c");
    left.register(&left_route).unwrap();
    right.register(&right_route).unwrap();
    let mut foreign = event(&right_route, "e1", question("proof"));
    let original = foreign.clone();
    assert_eq!(
        left.deliver(&owner, &left_route, &id("proof"), &foreign, None, never)
            .unwrap_err()
            .kind(),
        ErrorKind::InvalidInput
    );
    assert_eq!(
        left.retarget(&mut foreign).unwrap_err().kind(),
        ErrorKind::InvalidInput
    );
    assert_eq!(foreign, original);

    let mut sends = 0;
    let mut local = event(&left_route, "e1", question("proof"));
    assert_eq!(local.event, foreign.event);
    let receipt = left
        .deliver(
            &owner,
            &left_route,
            &id("proof"),
            &local,
            None,
            sent(&mut sends),
        )
        .unwrap();
    assert_eq!(receipt.disposition, DeliveryDisposition::Delivered);
    assert_eq!(
        left.acknowledge(&receipt, &mut foreign).unwrap_err().kind(),
        ErrorKind::InvalidInput
    );
    assert_eq!(foreign, original);
    assert!(matches!(
        left.acknowledge(&receipt, &mut local).unwrap(),
        AckEligibility::Eligible(_)
    ));
    assert_eq!(sends, 1);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn standalone_webhook_cannot_reuse_a_t3_thread_webhook() {
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    let webhook = "https://example.invalid/wake";
    store
        .register(&record(&t3("thread", Some("env"), webhook), "acct", "t3"))
        .unwrap();
    let hooked = |owner: &str, conversation: &str, url: &str| {
        record(
            &StandaloneHarnessAdapter::new(Some(id(owner)), None, Some(url.into())),
            "acct",
            conversation,
        )
    };
    assert_eq!(
        store
            .register(&hooked("owner", "standalone", webhook))
            .unwrap_err()
            .kind(),
        ErrorKind::AlreadyExists
    );
    let current = hooked("owner", "c", "https://example.invalid/own");
    store.register(&current).unwrap();
    assert_eq!(
        store
            .handoff(&current, hooked("next", "c", webhook))
            .err()
            .unwrap()
            .kind(),
        ErrorKind::AlreadyExists
    );
    assert!(store.route(&id("standalone")).unwrap().is_none());
    assert!(store.route(&id("c")).unwrap() == Some(current));
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn clarification_reply_refuses_a_question_from_another_account() {
    let root = temp_root();
    let left = AccountStore::open(&root, id("left")).unwrap();
    let owner = standalone("owner");
    let route = record(&owner, "left", "c");
    left.register(&route).unwrap();
    let asked = event(&route, "q1", question("proof"));
    let foreign = AccountEvent {
        account: id("right"),
        event: asked.event.clone(),
    };
    let reply = event(
        &route,
        "r1",
        EventPayload::ClarificationReply(ClarificationReply {
            question_event_id: id("q1"),
            text: "reply".into(),
            mark_answers: None,
        }),
    );
    assert_eq!(
        left.deliver(&owner, &route, &id("proof"), &reply, Some(&foreign), never)
            .unwrap_err()
            .kind(),
        ErrorKind::InvalidInput
    );
    let mut sends = 0;
    let receipt = left
        .deliver(
            &owner,
            &route,
            &id("proof"),
            &reply,
            Some(&asked),
            sent(&mut sends),
        )
        .unwrap();
    assert_eq!(receipt.disposition, DeliveryDisposition::Delivered);
    assert_eq!(sends, 1);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn concurrent_t3_threads_cannot_both_reserve_one_webhook() {
    let root = temp_root();
    let webhook = "https://example.invalid/wake";
    let claims: Vec<_> = std::thread::scope(|scope| {
        let workers: Vec<_> = (0..8)
            .map(|n| {
                let root = &root;
                scope.spawn(move || {
                    let store = AccountStore::open(root, id("acct")).unwrap();
                    let thread = t3(&format!("thread-{n}"), Some("env"), webhook);
                    let claim = record(&thread, "acct", &format!("c{n}"));
                    store.reserve_t3_webhook(&claim).map_err(|e| e.kind())
                })
            })
            .collect();
        workers.into_iter().map(|w| w.join().unwrap()).collect()
    });
    assert_eq!(claims.iter().filter(|c| c.is_ok()).count(), 1, "{claims:?}");
    assert!(claims
        .iter()
        .all(|c| c.is_ok() || *c == Err(ErrorKind::AlreadyExists)));
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn routes_without_webhooks_need_no_writable_state_root() {
    use std::os::unix::fs::PermissionsExt;
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    let polled = StandaloneHarnessAdapter::new(Some(id("owner")), Some(Transport::PollOnly), None);
    let current = record(&polled, "acct", "c");
    fs::set_permissions(&root, fs::Permissions::from_mode(0o500)).unwrap();
    let registered = store.register(&current);
    let handed = registered
        .as_ref()
        .ok()
        .map(|()| store.handoff(&current, record(&standalone("owner"), "acct", "c")));
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    fs::remove_dir_all(root).unwrap();
    registered.unwrap();
    handed.unwrap().unwrap();
}
