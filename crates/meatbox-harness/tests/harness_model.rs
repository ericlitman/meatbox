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
fn harness_handoff_and_delivery_model(t3: bool, steps: u16) {
    let nonce = StandaloneHarnessAdapter::default()
        .resolve_identity()
        .unwrap();
    let root = std::env::temp_dir().join(nonce.as_str());
    let conversation: ConversationId = "shared".parse().unwrap();
    let request: RequestId = "proof".parse().unwrap();
    let mut owners = [0, 0];
    let mut versions = [1, 1];
    let mut seen = HashSet::new();
    let mut executions = 0;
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
        let actor = adapter(t3, owner);
        let store = AccountStore::open(&root, account.clone()).unwrap();
        let route = store.route(&conversation).unwrap().unwrap();
        assert_eq!(route.route_version(), versions[i]);
        assert_eq!(
            route.route.owner_consumer_id,
            actor.resolve_identity().unwrap()
        );
        let mut event = EventEnvelope {
            event_id: format!("event-{}", (step >> 2) % 4).parse().unwrap(),
            owner_consumer_id: route.route.owner_consumer_id.clone(),
            conversation_id: conversation.clone(),
            delivery: DeliveryState::Saved,
            supersedes_event_id: None,
            payload: EventPayload::ClarificationQuestion(ClarificationQuestion {
                request_id: request.clone(),
                base_revision: 1,
                text: "private question".into(),
            }),
        };
        let event_id = event.event_id.clone();
        let first = seen.insert((i, owner, event_id.clone()));
        let receipt = store
            .deliver(actor.as_ref(), &route, &request, &event, None, |wake| {
                executions += 1;
                assert_eq!(wake.event_id, event_id);
                assert!(!serde_json::to_string(wake)
                    .unwrap()
                    .contains("private question"));
                Ok(())
            })
            .unwrap();
        assert_eq!(receipt.disposition == DeliveryDisposition::Delivered, first);
        assert_eq!(executions, seen.len());
        let reopened = AccountStore::open(&root, account.clone()).unwrap();
        let duplicate = reopened
            .deliver(actor.as_ref(), &route, &request, &event, None, |_| {
                panic!("repeated side effect")
            })
            .unwrap();
        assert_eq!(duplicate.disposition, DeliveryDisposition::Duplicate);
        let other = AccountStore::open(&root, accounts[1 - i].clone()).unwrap();
        assert_eq!(
            other.acknowledge(&receipt, &mut event).unwrap(),
            AckEligibility::StaleOwner
        );
        assert_eq!(event.delivery, DeliveryState::Saved);
        if step & 2 == 0 {
            assert!(matches!(
                store.acknowledge(&receipt, &mut event).unwrap(),
                AckEligibility::Eligible(_)
            ));
            assert_eq!(event.delivery, DeliveryState::Acknowledged);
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
        let handoff = store.handoff(&route, target.clone()).unwrap();
        assert_eq!(handoff.current.route_version(), versions[i]);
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
        handoff.retarget(&mut event).unwrap();
        store.complete_handoff(&handoff.handoff_id).unwrap();
        assert!(store.pending_handoffs().unwrap().is_empty());
        assert_eq!(event.event_id, event_id);
        assert_eq!(event.owner_consumer_id, next.resolve_identity().unwrap());
        assert_eq!(
            store.acknowledge(&receipt, &mut event).unwrap(),
            AckEligibility::StaleOwner
        );
        assert_eq!(event.delivery, DeliveryState::Saved);
        assert!(actor
            .validate_consumer_ownership(&handoff.current, &event)
            .is_err());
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

fn event(route: &RouteRecord, event_id: &str, payload: EventPayload) -> EventEnvelope {
    EventEnvelope {
        event_id: id(event_id),
        owner_consumer_id: route.route.owner_consumer_id.clone(),
        conversation_id: route.conversation_id.clone(),
        delivery: DeliveryState::Saved,
        supersedes_event_id: None,
        payload,
    }
}

fn question(request: &str) -> EventPayload {
    EventPayload::ClarificationQuestion(ClarificationQuestion {
        request_id: id(request),
        base_revision: 1,
        text: "question".into(),
    })
}

fn sent(log: &mut usize) -> impl FnOnce(&WakeEnvelope) -> Result<(), SendError> + '_ {
    |_| {
        *log += 1;
        Ok(())
    }
}

fn never(_: &WakeEnvelope) -> Result<(), SendError> {
    panic!("replayed side effect")
}

fn attempt(error: io::Error) -> AttemptId {
    error
        .get_ref()
        .and_then(|e| e.downcast_ref::<UncertainAttempt>())
        .expect("uncertain delivery")
        .attempt_id
        .clone()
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
    let owned = event(&route, "e1", question("proof"));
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
    let handoff = left
        .handoff(&current, record(&rotated, "left", "one"))
        .unwrap();
    left.complete_handoff(&handoff.handoff_id).unwrap();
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
        left.handoff(&handoff.current, record(&intruder, "left", "one"))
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
fn handoff_waits_for_in_flight_delivery() {
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    let owner = standalone("old");
    let route = record(&owner, "acct", "c");
    store.register(&route).unwrap();
    let next = record(&standalone("new"), "acct", "c");
    let wake = event(&route, "e1", question("proof"));
    let (done, finished) = mpsc::channel();
    let mut handoff = None;
    store
        .deliver(&owner, &route, &id("proof"), &wake, None, |_| {
            let (root, route) = (root.clone(), route.clone());
            handoff = Some(thread::spawn(move || {
                let result = AccountStore::open(&root, id("acct"))
                    .and_then(|store| store.handoff(&route, next));
                done.send(()).unwrap();
                result
            }));
            assert!(finished.recv_timeout(Duration::from_millis(300)).is_err());
            Ok(())
        })
        .unwrap();
    let moved = handoff.unwrap().join().unwrap().unwrap();
    assert_eq!(store.route(&id("c")).unwrap().unwrap().route_version(), 2);
    assert!(moved.current.route.owner_consumer_id != route.route.owner_consumer_id);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn delivery_callback_can_register_another_conversation() {
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    let owner = standalone("owner");
    let route = record(&owner, "acct", "first");
    store.register(&route).unwrap();
    let wake = event(&route, "e1", question("proof"));
    let other = record(&owner, "acct", "second");
    store
        .deliver(&owner, &route, &id("proof"), &wake, None, |_| {
            let (root, other) = (root.clone(), other.clone());
            let (done, finished) = mpsc::channel();
            thread::spawn(move || {
                let result = AccountStore::open(&root, id("acct")).and_then(|s| s.register(&other));
                done.send(result).unwrap();
            });
            finished
                .recv_timeout(Duration::from_secs(5))
                .expect("register deadlocked behind delivery")
                .unwrap();
            Ok(())
        })
        .unwrap();
    assert!(store.route(&id("second")).unwrap() == Some(other));
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn handoff_requires_completing_the_pending_one() {
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    let first = record(&standalone("a"), "acct", "c");
    store.register(&first).unwrap();
    let moved = store
        .handoff(&first, record(&standalone("b"), "acct", "c"))
        .unwrap();
    let third = record(&standalone("c"), "acct", "c");
    assert_eq!(
        store
            .handoff(&moved.current, third.clone())
            .err()
            .unwrap()
            .kind(),
        ErrorKind::ResourceBusy
    );
    assert_eq!(store.pending_handoffs().unwrap().len(), 1);
    store.complete_handoff(&moved.handoff_id).unwrap();
    let last = store.handoff(&moved.current, third).unwrap();
    assert_eq!(last.current.route_version(), 3);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn acknowledgement_requires_current_route_without_pending_handoff() {
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    let owner = standalone("old");
    let route = record(&owner, "acct", "c");
    store.register(&route).unwrap();
    let mut wake = event(&route, "e1", question("proof"));
    let mut sends = 0;
    let receipt = store
        .deliver(&owner, &route, &id("proof"), &wake, None, sent(&mut sends))
        .unwrap();
    let handoff = store
        .handoff(&route, record(&standalone("new"), "acct", "c"))
        .unwrap();
    assert_eq!(
        store.acknowledge(&receipt, &mut wake).unwrap(),
        AckEligibility::StaleOwner
    );
    assert_eq!(wake.delivery, DeliveryState::Saved);
    handoff.retarget(&mut wake).unwrap();
    store.complete_handoff(&handoff.handoff_id).unwrap();
    assert_eq!(
        store.acknowledge(&receipt, &mut wake).unwrap(),
        AckEligibility::StaleOwner
    );
    assert_eq!(wake.delivery, DeliveryState::Saved);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn reconciliation_binds_to_account_and_attempt() {
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    let owner = standalone("owner");
    let route = record(&owner, "acct", "c");
    store.register(&route).unwrap();
    let request = id("proof");
    let wake = event(&route, "e1", question("proof"));
    let timed_out = || {
        attempt(
            store
                .deliver(&owner, &route, &request, &wake, None, |_| {
                    Err(SendError::Uncertain(io::Error::other("timed out")))
                })
                .unwrap_err(),
        )
    };
    let blocked = || {
        attempt(
            store
                .deliver(&owner, &route, &request, &wake, None, never)
                .unwrap_err(),
        )
    };
    let reconcile = |record: &RouteRecord, attempt: &AttemptId, resolution| {
        store.reconcile_interrupted(&owner, record, &wake, attempt, resolution)
    };

    let first = timed_out();
    let foreign = record(&owner, "other", "c");
    assert!(reconcile(&foreign, &first, ReconcileResolution::ConfirmedNotDelivered).is_err());
    assert!(reconcile(&foreign, &first, ReconcileResolution::ConfirmedDelivered).is_err());
    assert_eq!(blocked(), first);
    reconcile(&route, &first, ReconcileResolution::ConfirmedNotDelivered).unwrap();

    let second = timed_out();
    assert_ne!(first, second);
    assert!(reconcile(&route, &first, ReconcileResolution::ConfirmedNotDelivered).is_err());
    assert_eq!(blocked(), second);
    reconcile(&route, &second, ReconcileResolution::ConfirmedDelivered).unwrap();
    let receipt = store
        .deliver(&owner, &route, &request, &wake, None, never)
        .unwrap();
    assert_eq!(receipt.disposition, DeliveryDisposition::Duplicate);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn clarification_reply_binds_to_its_question() {
    let route = record(&standalone("owner"), "acct", "c");
    let asked = event(&route, "q1", question("proof"));
    let reply = event(
        &route,
        "r1",
        EventPayload::ClarificationReply(ClarificationReply {
            question_event_id: id("q1"),
            text: "reply".into(),
        }),
    );
    let request = id("proof");
    let wake = WakeEnvelope::new(&request, &reply, Some(&asked)).unwrap();
    assert_eq!(wake.event_kind, "clarificationReply");
    assert!(WakeEnvelope::new(&request, &reply, None).is_err());
    assert!(WakeEnvelope::new(&id("other"), &reply, Some(&asked)).is_err());
    let other_request = event(&route, "q1", question("other"));
    assert!(WakeEnvelope::new(&request, &reply, Some(&other_request)).is_err());
    let other_question = event(&route, "q2", question("proof"));
    assert!(WakeEnvelope::new(&request, &reply, Some(&other_question)).is_err());
    let mut elsewhere = asked.clone();
    elsewhere.conversation_id = id("elsewhere");
    assert!(WakeEnvelope::new(&request, &reply, Some(&elsewhere)).is_err());
    let not_a_question = event(&route, "q1", reply.payload.clone());
    assert!(WakeEnvelope::new(&request, &reply, Some(&not_a_question)).is_err());
}

#[test]
fn uncertain_sends_block_replay_until_reconciled() {
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    let owner = standalone("owner");
    let route = record(&owner, "acct", "c");
    store.register(&route).unwrap();
    let request = id("proof");
    let mut sends = 0;
    let reconcile = |wake: &EventEnvelope, attempt: &AttemptId, resolution| {
        store.reconcile_interrupted(&owner, &route, wake, attempt, resolution)
    };

    let failed_hook = event(&route, "hook", question("proof"));
    let hook_attempt = attempt(
        store
            .deliver(&owner, &route, &request, &failed_hook, None, |wake| {
                wake.exec(Command::new("sh").args(["-c", "cat >/dev/null; exit 3"]))
            })
            .unwrap_err(),
    );
    let replay = store
        .deliver(&owner, &route, &request, &failed_hook, None, never)
        .unwrap_err();
    assert_eq!(attempt(replay), hook_attempt);
    reconcile(
        &failed_hook,
        &hook_attempt,
        ReconcileResolution::ConfirmedNotDelivered,
    )
    .unwrap();
    let receipt = store
        .deliver(
            &owner,
            &route,
            &request,
            &failed_hook,
            None,
            sent(&mut sends),
        )
        .unwrap();
    assert_eq!(receipt.disposition, DeliveryDisposition::Delivered);
    assert_eq!(sends, 1);

    let unspawned = event(&route, "unspawned", question("proof"));
    store
        .deliver(&owner, &route, &request, &unspawned, None, |wake| {
            wake.exec(&mut Command::new("/nonexistent/meatbox-hook"))
        })
        .unwrap_err();
    assert!(reconcile(
        &unspawned,
        &id("none"),
        ReconcileResolution::ConfirmedDelivered
    )
    .is_err());
    let receipt = store
        .deliver(&owner, &route, &request, &unspawned, None, sent(&mut sends))
        .unwrap();
    assert_eq!(receipt.disposition, DeliveryDisposition::Delivered);
    assert_eq!(sends, 2);

    let crashed = event(&route, "crashed", question("proof"));
    catch_unwind(AssertUnwindSafe(|| {
        store.deliver(&owner, &route, &request, &crashed, None, |_| {
            panic!("process died mid-send")
        })
    }))
    .unwrap_err();
    let reopened = AccountStore::open(&root, id("acct")).unwrap();
    let crash_attempt = attempt(
        reopened
            .deliver(&owner, &route, &request, &crashed, None, never)
            .unwrap_err(),
    );
    reconcile(
        &crashed,
        &crash_attempt,
        ReconcileResolution::ConfirmedDelivered,
    )
    .unwrap();
    let receipt = reopened
        .deliver(&owner, &route, &request, &crashed, None, never)
        .unwrap();
    assert_eq!(receipt.disposition, DeliveryDisposition::Duplicate);
    let mut acknowledged = crashed.clone();
    assert!(matches!(
        reopened.acknowledge(&receipt, &mut acknowledged).unwrap(),
        AckEligibility::Eligible(_)
    ));
    assert!(reconcile(
        &crashed,
        &crash_attempt,
        ReconcileResolution::ConfirmedNotDelivered
    )
    .is_err());
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn pending_handoff_survives_restart() {
    let root = temp_root();
    let route = record(&standalone("old"), "acct", "c");
    let next = record(&standalone("new"), "acct", "c");
    let mut waiting = event(&route, "e1", question("proof"));
    let id = AccountStore::open(&root, id("acct"))
        .and_then(|store| {
            store.register(&route)?;
            store.handoff(&route, next)
        })
        .unwrap()
        .handoff_id;
    let restarted = AccountStore::open(&root, self::id("acct")).unwrap();
    let pending = restarted.pending_handoffs().unwrap();
    assert_eq!(pending.len(), 1);
    assert_eq!(pending[0].handoff_id, id);
    assert!(Some(&pending[0].current) == restarted.route(&self::id("c")).unwrap().as_ref());
    pending[0].retarget(&mut waiting).unwrap();
    assert_eq!(
        waiting.owner_consumer_id,
        pending[0].current.route.owner_consumer_id
    );
    restarted.complete_handoff(&id).unwrap();
    restarted.complete_handoff(&id).unwrap();
    assert!(restarted.pending_handoffs().unwrap().is_empty());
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
