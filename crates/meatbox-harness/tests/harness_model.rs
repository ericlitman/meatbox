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
        let version = versions[i];
        let actor = adapter(t3, owner);
        let store = AccountStore::open(&root, account.clone()).unwrap();
        let route = store.route(&conversation).unwrap().unwrap();
        assert_eq!(route.route_version(), version);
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
        let key = (i, owner, version, event_id.clone());
        let first = !seen.contains(&key);
        if step & 16 != 0 {
            let failed = store.deliver(actor.as_ref(), &route, &request, &event, None, |_| {
                Err(io::Error::other("hook failed"))
            });
            assert_eq!(failed.is_err(), first);
        }
        seen.insert(key);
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
        assert_eq!(receipt.disposition == DeliveryDisposition::Delivered, first);
        assert_eq!(executions, seen.len());
        let reopened = AccountStore::open(&root, account.clone()).unwrap();
        let duplicate = reopened
            .deliver(actor.as_ref(), &route, &request, &event, None, never)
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
        assert_eq!(event.event_id, event_id);
        assert_eq!(event.owner_consumer_id, next.resolve_identity().unwrap());
        assert_eq!(
            store.acknowledge(&receipt, &mut event).unwrap(),
            AckEligibility::StaleOwner
        );
        assert_eq!(event.delivery, DeliveryState::Saved);
        assert!(actor.validate_consumer_ownership(&moved, &event).is_err());
        let redelivered = store
            .deliver(next.as_ref(), &moved, &request, &event, None, |_| {
                executions += 1;
                Ok(())
            })
            .unwrap();
        let fresh = seen.insert((i, owners[i], versions[i], event_id.clone()));
        assert_eq!(
            redelivered.disposition == DeliveryDisposition::Delivered,
            fresh
        );
        assert_eq!(executions, seen.len());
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
    assert_eq!(wake.delivery, DeliveryState::Saved);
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
                    Ok((ack, nested.disposition, earlier.delivery))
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
    assert_eq!(moved.owner_consumer_id, v1.route.owner_consumer_id);
    for (receipt, event) in [
        (&unmoved_receipt, &mut unmoved),
        (&moved_receipt, &mut moved),
    ] {
        assert_eq!(
            store.acknowledge(receipt, event).unwrap(),
            AckEligibility::StaleOwner
        );
        assert_eq!(event.delivery, DeliveryState::Saved);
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
    let wake = WakeEnvelope::new(&id("acct"), &request, &reply, Some(&asked)).unwrap();
    assert_eq!(wake.event_kind, "clarificationReply");
    assert!(WakeEnvelope::new(&id("acct"), &request, &reply, None).is_err());
    assert!(WakeEnvelope::new(&id("acct"), &id("other"), &reply, Some(&asked)).is_err());
    let other_request = event(&route, "q1", question("other"));
    assert!(WakeEnvelope::new(&id("acct"), &request, &reply, Some(&other_request)).is_err());
    let other_question = event(&route, "q2", question("proof"));
    assert!(WakeEnvelope::new(&id("acct"), &request, &reply, Some(&other_question)).is_err());
    let mut elsewhere = asked.clone();
    elsewhere.conversation_id = id("elsewhere");
    assert!(WakeEnvelope::new(&id("acct"), &request, &reply, Some(&elsewhere)).is_err());
    let not_a_question = event(&route, "q1", reply.payload.clone());
    assert!(WakeEnvelope::new(&id("acct"), &request, &reply, Some(&not_a_question)).is_err());
}

#[test]
fn wake_names_its_account() {
    let route = record(&standalone("owner"), "-acct", "c");
    let asked = event(&route, "q1", question("proof"));
    let wake = WakeEnvelope::new(&id("-acct"), &id("proof"), &asked, None).unwrap();
    assert_eq!(
        wake.next_command,
        ["meatbox", "get", "--account=-acct", "--", "proof"]
    );
    let json = serde_json::to_value(&wake).unwrap();
    assert_eq!(json["account"], "-acct");
}

#[test]
fn failed_sends_record_nothing_and_the_next_delivery_sends_again() {
    let root = temp_root();
    let store = AccountStore::open(&root, id("acct")).unwrap();
    let owner = standalone("owner");
    let route = record(&owner, "acct", "c");
    store.register(&route).unwrap();
    let request = id("proof");
    let mut sends = 0;
    let retried = |store: &AccountStore, wake: &EventEnvelope, sends: &mut usize| {
        let receipt = store
            .deliver(&owner, &route, &request, wake, None, sent(sends))
            .unwrap();
        assert_eq!(receipt.disposition, DeliveryDisposition::Delivered);
        let repeat = store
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
    assert_eq!(sends, 3);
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
    assert_eq!(waiting.owner_consumer_id, current.route.owner_consumer_id);
    assert!(restarted.retarget(&mut handled).is_err());
    assert_eq!(handled.owner_consumer_id, route.route.owner_consumer_id);
    assert_eq!(handled.delivery, DeliveryState::Acknowledged);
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
