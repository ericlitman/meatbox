use meatbox_core::*;
use meatbox_harness::*;
use std::collections::HashSet;
use std::fs;

fn adapter(t3: bool, owner: u8) -> Box<dyn HarnessAdapter> {
    let id = format!("worker-{owner}");
    if t3 {
        Box::new(T3HarnessAdapter::new(
            id,
            None,
            Some("test".into()),
            Some("https://example.invalid/wake".into()),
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
            .deliver(actor.as_ref(), &route, &request, &event, |wake| {
                executions += 1;
                assert_eq!(wake.event_id, event_id);
                assert!(!serde_json::to_string(wake)?.contains("private question"));
                Ok(())
            })
            .unwrap();
        assert_eq!(receipt.disposition == DeliveryDisposition::Delivered, first);
        assert_eq!(executions, seen.len());
        let reopened = AccountStore::open(&root, account.clone()).unwrap();
        let duplicate = reopened
            .deliver(actor.as_ref(), &route, &request, &event, |_| {
                panic!("repeated side effect")
            })
            .unwrap();
        assert_eq!(duplicate.disposition, DeliveryDisposition::Duplicate);
        let AckEligibility::Eligible(ack) = store.ack_eligibility(&receipt).unwrap() else {
            panic!("owner cannot acknowledge delivered event");
        };
        let other = AccountStore::open(&root, accounts[1 - i].clone()).unwrap();
        assert_eq!(
            other.ack_eligibility(&receipt).unwrap(),
            AckEligibility::StaleOwner
        );
        if step & 2 == 0 {
            event.acknowledge(&ack).unwrap();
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
            .deliver(actor.as_ref(), &route, &request, &event, |_| panic!(
                "stale delivery"
            ))
            .is_err());
        handoff.retarget(&mut event).unwrap();
        assert_eq!(event.event_id, event_id);
        assert_eq!(event.owner_consumer_id, next.resolve_identity().unwrap());
        assert!(event.acknowledge(&ack).is_err());
        assert_eq!(
            store.ack_eligibility(&receipt).unwrap(),
            AckEligibility::StaleOwner
        );
        assert!(actor
            .validate_consumer_ownership(&handoff.current, &event)
            .is_err());
    }
    fs::remove_dir_all(root).unwrap();
}
