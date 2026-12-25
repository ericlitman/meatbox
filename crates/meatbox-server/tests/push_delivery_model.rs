mod support;

use axum::{body::Body, http::StatusCode};
use futures_util::future::BoxFuture;
use meatbox_server::{
    apns::collapse_id,
    push::{Delivery, Notification, PushProvider},
    Service, Webhooks,
};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    collections::VecDeque,
    future::Future,
    sync::{Arc, Mutex},
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use support::*;
use tokio::sync::Notify;

const APNS_PAYLOAD_LIMIT: usize = 4096;

const ACCEPTED: Delivery = Delivery::Response {
    status: StatusCode::OK,
    reason: None,
    timestamp_ms: None,
};

fn unregistered(timestamp_ms: Option<i64>) -> Delivery {
    Delivery::Response {
        status: StatusCode::GONE,
        reason: Some("Unregistered".into()),
        timestamp_ms,
    }
}

#[derive(Default)]
struct MockPushProvider {
    pause: Option<(Notify, Notify)>,
    stall: Mutex<Option<Arc<Notify>>>,
    responses: Mutex<VecDeque<Delivery>>,
    pending: Mutex<Vec<(String, Value)>>,
    expiries: Mutex<Vec<Option<i64>>>,
}

impl PushProvider for MockPushProvider {
    fn send<'a>(&'a self, job: &'a Notification) -> BoxFuture<'a, Delivery> {
        Box::pin(async move {
            self.pending
                .lock()
                .unwrap()
                .push((job.token_hex.clone(), job.payload.clone()));
            self.expiries.lock().unwrap().push(job.expires_at);
            let stall = self.stall.lock().unwrap().take();
            if let Some(release) = stall {
                release.notified().await;
            }
            if let Some((started, resume)) = &self.pause {
                started.notify_one();
                resume.notified().await;
            }
            self.responses
                .lock()
                .unwrap()
                .pop_front()
                .unwrap_or(ACCEPTED)
        })
    }
}

impl MockPushProvider {
    async fn inbox(self: &Arc<Self>) -> Inbox {
        let dir = tempfile::tempdir().unwrap();
        let service = Service::open_with_push_provider(
            dir.path().into(),
            "https://inbox.example".into(),
            true,
            Webhooks::PublicOnly,
            self.clone(),
        )
        .await
        .unwrap();
        let owner = Client {
            router: service.router(),
            token: service.bootstrap_token.clone().unwrap(),
        };
        owner
            .call("POST", "/projects", json!({"slug":"demo"}), 201)
            .await;
        Inbox {
            service,
            owner,
            dir,
        }
    }

    async fn drain(&self, inbox: &Inbox) -> Vec<(String, Value)> {
        inbox.service.dispatch_pending_pushes().await.unwrap();
        std::mem::take(&mut *self.pending.lock().unwrap())
    }
}

impl Client {
    async fn register(&self, token: &str) {
        self.call(
            "PUT",
            "/devices/push",
            json!({"deviceId":"test","platform":"ios",
            "environment":"sandbox","tokenHex":token}),
            204,
        )
        .await;
    }

    async fn register_with(&self, token: &str, settings: Value) {
        let mut body = json!({"deviceId":"test","platform":"ios",
            "environment":"sandbox","tokenHex":token});
        body.as_object_mut()
            .unwrap()
            .extend(settings.as_object().unwrap().clone());
        self.call("PUT", "/devices/push", body, 204).await;
    }

    async fn status(&self) -> Value {
        self.call("GET", "/notifications/status", Value::Null, 200)
            .await
    }

    async fn review(&self, rid: Option<&str>, ttl: u32, expected: u16) {
        self.call(
            "PUT",
            "/devices/active-review",
            json!({"requestId":rid,"ttlSeconds":ttl}),
            expected,
        )
        .await;
    }

    async fn revise(&self, rid: &str, revision: u32) {
        let mut replacement = self
            .call("GET", &format!("/requests/{rid}"), Value::Null, 200)
            .await["request"]
            .clone();
        replacement["revision"]["revision"] = json!(revision + 1);
        replacement["revision"]["changeSummary"] = json!("updated");
        replacement["presentation"]["question"] = json!(format!("Revision {}?", revision + 1));
        replacement["presentation"]["lead"] = json!("Choose again.");
        let typed: meatbox_core::DecisionRequest =
            serde_json::from_value(replacement.clone()).unwrap();
        replacement["revision"]["contentDigest"] =
            json!(meatbox_core::canonical_content_digest(&typed).unwrap());
        self.call(
            "POST",
            &format!("/requests/{rid}/revisions"),
            json!({"requestId":rid,"baseRevision":revision,"replacement":replacement}),
            200,
        )
        .await;
    }

    async fn issue(&self, kind: &str) -> (Self, String) {
        let row = self
            .call(
                "POST",
                "/credentials",
                json!({"credentialKind":kind,
            "allowAllProjects":true,"label":"device","allowedOperations":["*"]}),
                201,
            )
            .await;
        (
            Self {
                router: self.router.clone(),
                token: row["token"].as_str().unwrap().into(),
            },
            row["credentialId"].as_str().unwrap().into(),
        )
    }
}

#[tear_pbt::test]
fn delivery_model(commands: Vec<u8>) {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async {
            let provider = Arc::new(MockPushProvider::default());
            let inbox = provider.inbox().await;
            let owner = &inbox.owner;
            let rid = owner.create().await;
            let mut token = None;
            let mut reading = false;
            let mut revision = 1;
            for op in commands {
                let mut expected = None;
                match op % 7 {
                    0 | 1 => {
                        let next = if op % 7 == 0 { "aaaa" } else { "bbbb" };
                        owner.register(next).await;
                        token = Some(next);
                    }
                    2 => {
                        assert_eq!(
                            owner.raw("DELETE", "/devices/push", Body::empty()).await.0,
                            204
                        );
                        token = None;
                        reading = false;
                    }
                    3 | 4 => {
                        reading = op % 7 == 3;
                        owner.review(reading.then_some(&rid), 120, 204).await;
                    }
                    _ => {
                        owner.revise(&rid, revision).await;
                        revision += 1;
                        if !reading {
                            expected = token
                        }
                    }
                }
                let deliveries = provider.drain(&inbox).await;
                assert_eq!(deliveries.len(), usize::from(expected.is_some()));
                if let Some(token) = expected {
                    assert_eq!(deliveries[0].0, token);
                    assert_eq!(deliveries[0].1["revision"], revision);
                    assert_eq!(
                        deliveries[0].1["aps"]["alert"],
                        json!({"title":"demo","body":format!("Revision {revision}? Choose again.")})
                    );
                }
                assert_eq!(owner.status().await["registered"], token.is_some());
            }
        });
}

#[tokio::test]
async fn decision_alert_badge_cursor_and_reordered_delivery() {
    let provider = Arc::new(MockPushProvider::default());
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    let legacy_hidden_preview = json!({"previewMode":"hidden"});
    owner.register_with("Aa", legacy_hidden_preview).await;
    let rid = owner.create().await;
    assert_eq!(rid, owner.create().await);
    let snapshot = owner.call("GET", "/sync/snapshot", Value::Null, 200).await;
    let account = &snapshot["requests"][0]["authority"]["recipientId"];
    let mut artifact = command();
    artifact["idempotencyKey"] = json!("quiet");
    artifact["interaction"] = json!({"kind":"artifact","whatChanged":"Private evidence"});
    owner.call("POST", "/requests", artifact, 200).await;
    let escaped = "\u{1}".repeat(160);
    let project = snapshot["requests"][0]["identity"]["projectId"]
        .as_str()
        .unwrap();
    owner
        .call(
            "PATCH",
            &format!("/projects/{project}"),
            json!({"displayName":escaped}),
            200,
        )
        .await;
    let mut second = command();
    second["presentation"]["question"] = json!(escaped);
    second["idempotencyKey"] = json!("second");
    owner.call("POST", "/requests", second, 200).await;
    let mut pushes = provider.drain(&inbox).await;
    assert_eq!(pushes.len(), 2);
    let newest = pushes.pop().unwrap().1;
    assert_eq!(
        newest["aps"]["alert"],
        json!({"title":escaped,"body":escaped})
    );
    assert!(serde_json::to_vec(&newest).unwrap().len() < APNS_PAYLOAD_LIMIT);
    let (token, first) = pushes.pop().unwrap();
    assert_eq!(token, "aa");
    assert!(newest["eventSeq"].as_u64() > first["eventSeq"].as_u64());
    assert_eq!(
        first,
        json!({"accountId":account,"requestId":rid,"revision":1,
        "eventSeq":snapshot["cursor"],
        "updatedAt":snapshot["requests"][0]["revision"]["updatedAt"],
        "aps":{"alert":{"title":"demo","body":"Choose a color"},
        "badge":2,"interruption-level":"active","sound":"paper.caf","mutable-content":1,
        "content-available":1}})
    );
    assert!(provider.drain(&inbox).await.is_empty());
    assert!(owner.status().await["lastApnsAcceptedAt"].is_string());
    owner.revise(&rid, 1).await;
    owner
        .call(
            "POST",
            &format!("/requests/{rid}/cancel"),
            json!({"requestId":rid,"baseRevision":2,"reason":"done",
            "replacementRequestId":newest["requestId"]}),
            200,
        )
        .await;
    let detail = owner
        .call("GET", &format!("/requests/{rid}"), Value::Null, 200)
        .await;
    assert_eq!(detail["replacementRequestId"], newest["requestId"]);
    assert!(provider.drain(&inbox).await.is_empty());
}

#[tokio::test]
async fn only_ios_alerts_invoke_the_notification_service() {
    for platform in ["ios", "macos"] {
        for sound in [false, true] {
            let provider = Arc::new(MockPushProvider::default());
            let inbox = provider.inbox().await;
            inbox
                .owner
                .register_with("aa", json!({"platform":platform,"soundsEnabled":sound}))
                .await;
            inbox.owner.create_with("alert").await;
            let [(_, payload)]: [_; 1] = provider.drain(&inbox).await.try_into().unwrap();
            let aps = &payload["aps"];
            for key in ["mutable-content", "content-available"] {
                assert_eq!(aps.get(key), (platform == "ios").then_some(&json!(1)));
            }
            let expected_sound = sound.then(|| {
                if platform == "macos" {
                    json!("paper.aiff")
                } else {
                    json!("paper.caf")
                }
            });
            assert_eq!(aps.get("sound"), expected_sound.as_ref());
            assert!(serde_json::to_vec(&payload).unwrap().len() <= APNS_PAYLOAD_LIMIT);
        }
    }
}

#[tokio::test]
async fn alert_sound_follows_each_devices_latest_preference() {
    let provider = Arc::new(MockPushProvider::default());
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    let (other, _) = owner.issue("owner_device").await;
    other
        .register_with("bb", json!({"deviceId":"other","soundsEnabled":true}))
        .await;
    owner.register("aa").await;
    for (key, settings, enabled) in [
        (
            "off",
            json!({"soundsEnabled":false,"tokenRefreshed":false}),
            false,
        ),
        ("legacy", json!({"tokenRefreshed":true}), false),
        (
            "on",
            json!({"soundsEnabled":true,"tokenRefreshed":false}),
            true,
        ),
    ] {
        owner.create_with(key).await;
        owner.register_with("aa", settings).await;
        let mut pushes = provider.drain(&inbox).await;
        pushes.sort_by(|a, b| a.0.cmp(&b.0));
        let [(first, payload), (second, mut expected)]: [_; 2] = pushes.try_into().unwrap();
        assert_eq!((first.as_str(), second.as_str()), ("aa", "bb"));
        assert_eq!(expected["aps"]["sound"], "paper.caf");
        if !enabled {
            expected["aps"].as_object_mut().unwrap().remove("sound");
        }
        assert_eq!(payload, expected);
    }
}

#[tokio::test]
async fn token_repairing_revoke_and_owners_only() {
    let provider = Arc::new(MockPushProvider::default());
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    let (other, id) = owner.issue("owner_device").await;
    owner.register("aa").await;
    other.register("AA").await;
    assert_eq!(owner.status().await["registered"], false);
    let rid = owner.create().await;
    assert_eq!(provider.drain(&inbox).await.len(), 1);
    owner.revise(&rid, 1).await;
    owner
        .call(
            "POST",
            &format!("/credentials/{id}/revoke"),
            Value::Null,
            200,
        )
        .await;
    assert!(provider.drain(&inbox).await.is_empty());
    other
        .call("GET", "/notifications/status", Value::Null, 401)
        .await;
    let (publisher, _) = owner.issue("publisher").await;
    for (method, path, body) in [
        ("GET", "/notifications/status", Value::Null),
        ("PUT", "/devices/active-review", json!({"requestId":null})),
        (
            "PUT",
            "/devices/push",
            json!({"deviceId":"test","platform":"ios",
            "environment":"sandbox","tokenHex":"aa"}),
        ),
        ("DELETE", "/devices/push", Value::Null),
    ] {
        publisher.call(method, path, body, 403).await;
    }
}

#[tokio::test]
async fn lease_rotation_failures_and_unregistered() {
    let provider = Arc::new(MockPushProvider::default());
    provider.responses.lock().unwrap().extend([
        Delivery::Response {
            status: StatusCode::SERVICE_UNAVAILABLE,
            reason: Some("Shutdown".into()),
            timestamp_ms: None,
        },
        ACCEPTED,
        unregistered(None),
    ]);
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    owner.register("aa").await;
    let rid = owner.create().await;
    owner.register("bb").await;
    assert_eq!(provider.drain(&inbox).await[0].0, "bb");
    let failed = owner.status().await;
    assert_eq!(failed["lastApnsStatus"], 503);
    assert_eq!(
        registration_column(&inbox, "last_apns_reason")
            .await
            .as_deref(),
        Some("Shutdown")
    );
    assert!(failed["lastApnsAcceptedAt"].is_null());
    for ttl in [0, 121] {
        owner.review(Some(&rid), ttl, 400).await
    }
    owner.review(Some(&rid), 120, 204).await;
    owner.revise(&rid, 1).await;
    owner.review(None, 0, 204).await;
    assert!(provider.drain(&inbox).await.is_empty());
    owner.revise(&rid, 2).await;
    assert_eq!(provider.drain(&inbox).await.len(), 1);
    let accepted = owner.status().await;
    assert_eq!(registration_column(&inbox, "last_apns_reason").await, None);
    assert!(accepted["lastApnsAcceptedAt"].is_string());
    owner.revise(&rid, 3).await;
    assert_eq!(provider.drain(&inbox).await.len(), 1);
    let gone = owner.status().await;
    assert_eq!(gone["registered"], false);
    assert_eq!(gone["lastApnsStatus"], 410);
    assert_eq!(gone["lastApnsAcceptedAt"], accepted["lastApnsAcceptedAt"]);
    owner.revise(&rid, 4).await;
    assert!(provider.drain(&inbox).await.is_empty());
}

#[tokio::test]
async fn no_key_preserves_inbox() {
    let inbox = Inbox::open().await;
    let path = inbox.dir.path().join("meatbox.sqlite3");
    let owner = &inbox.owner;
    owner.register("aa").await;
    let rid = owner.create().await;
    inbox.service.dispatch_pending_pushes().await.unwrap();
    let status = owner.status().await;
    let queued: i64 = tokio::task::spawn_blocking(move || {
        rusqlite::Connection::open(path)
            .unwrap()
            .query_row("SELECT count(*) FROM push_deliveries", [], |row| row.get(0))
            .unwrap()
    })
    .await
    .unwrap();
    assert_eq!(queued, 0);
    assert_eq!(status["pushAvailable"], false);
    assert!(status["lastApnsAcceptedAt"].is_null());
    owner
        .call(
            "POST",
            &format!("/requests/{rid}/answer"),
            submission(&rid),
            200,
        )
        .await;
}

#[test]
fn collapse_ids_are_bounded() {
    assert_eq!(collapse_id(&"x".repeat(64)), "x".repeat(64));
    let long = "x".repeat(65);
    assert_eq!(collapse_id(&long), hex::encode(Sha256::digest(long)));
}

#[tokio::test]
async fn late_unregistered_response_cannot_invalidate_a_rotated_token() {
    let provider = Arc::new(MockPushProvider {
        pause: Some((Notify::new(), Notify::new())),
        responses: Mutex::new(VecDeque::from([unregistered(None)])),
        ..Default::default()
    });
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    owner.register("aa").await;
    let mut staged = command();
    staged["mode"] = json!("staged");
    let data = owner.call("POST", "/requests", staged, 200).await;
    assert!(provider.drain(&inbox).await.is_empty());
    let rid = data["requestId"].as_str().unwrap();
    owner
        .call(
            "POST",
            &format!("/requests/{rid}/publish"),
            json!({"revision":1}),
            200,
        )
        .await;
    let (started, resume) = provider.pause.as_ref().unwrap();
    let rotate = async {
        started.notified().await;
        owner.register("bb").await;
        resume.notify_one();
    };
    let (sent, ()) = tokio::time::timeout(std::time::Duration::from_secs(5), async {
        tokio::join!(provider.drain(&inbox), rotate)
    })
    .await
    .unwrap();
    assert_eq!(sent[0].0, "aa");
    let status = owner.status().await;
    assert_eq!(status["registered"], true);
    assert!(status["lastApnsStatus"].is_null());
    assert_eq!(registration_column(&inbox, "last_apns_reason").await, None);
    owner.revise(rid, 1).await;
    resume.notify_one();
    assert_eq!(provider.drain(&inbox).await[0].0, "bb");
}

fn paused() -> Arc<MockPushProvider> {
    Arc::new(MockPushProvider {
        pause: Some((Notify::new(), Notify::new())),
        ..Default::default()
    })
}

#[tokio::test]
async fn cancelled_send_keeps_the_queued_push() {
    let provider = paused();
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    owner.register("aa").await;
    let rid = owner.create().await;
    let (started, resume) = provider.pause.as_ref().unwrap();
    tokio::select! {
        _ = provider.drain(&inbox) => panic!("send finished while paused"),
        () = started.notified() => {}
    }
    resume.notify_one();
    let sent = provider.drain(&inbox).await;
    assert_eq!(sent.len(), 2);
    assert_eq!(sent[1].1["requestId"], rid);
    assert!(provider.drain(&inbox).await.is_empty());
}

#[tokio::test]
async fn preview_edit_during_send_keeps_the_delivery_result() {
    let provider = paused();
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    owner.register("aa").await;
    owner.create().await;
    let (started, resume) = provider.pause.as_ref().unwrap();
    let edit = async {
        started.notified().await;
        owner
            .register_with(
                "aa",
                json!({"previewMode":"hidden","quietArtifactsMuted":false}),
            )
            .await;
        resume.notify_one();
    };
    tokio::join!(provider.drain(&inbox), edit);
    let status = owner.status().await;
    assert_eq!(status["lastApnsStatus"], 200);
    assert!(status["lastApnsAcceptedAt"].is_string());
}

#[tokio::test]
async fn artifact_alerts_follow_quiet_artifacts_preference() {
    let provider = Arc::new(MockPushProvider::default());
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    let (other, _) = owner.issue("owner_device").await;
    owner
        .register_with("aa", json!({"quietArtifactsMuted":false}))
        .await;
    other
        .register_with("bb", json!({"deviceId":"other","quietArtifactsMuted":true}))
        .await;
    let mut artifact = command();
    artifact["interaction"] = json!({"kind":"artifact","whatChanged":"Private evidence"});
    let rid = owner.call("POST", "/requests", artifact, 200).await["requestId"].clone();
    let sent = provider.drain(&inbox).await;
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0].0, "aa");
    assert_eq!(sent[0].1["requestId"], rid);
    assert_eq!(
        sent[0].1["aps"]["alert"],
        json!({"title":"demo","body":"Choose a color"})
    );
}

#[tokio::test]
async fn review_before_registration_suppresses_push() {
    let provider = Arc::new(MockPushProvider::default());
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    let rid = owner.create().await;
    owner.review(Some(&rid), 120, 204).await;
    owner.register("aa").await;
    owner.revise(&rid, 1).await;
    assert!(provider.drain(&inbox).await.is_empty());
    owner.review(None, 0, 204).await;
    owner.revise(&rid, 2).await;
    assert_eq!(provider.drain(&inbox).await.len(), 1);
}

#[tokio::test]
async fn clarification_reply_notifies_again() {
    let provider = Arc::new(MockPushProvider::default());
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    owner.register("aa").await;
    let rid = owner.create().await;
    let first = provider.drain(&inbox).await;
    assert_eq!(first.len(), 1);
    let ask = json!({"requestId":rid,"baseRevision":1,"text":"Which shade?"});
    let (status, receipt) = owner
        .send(
            "POST",
            &format!("/requests/{rid}/clarifications"),
            Body::from(ask.to_string()),
            &[("idempotency-key", "ask-1")],
        )
        .await;
    assert_eq!(status, 200, "{receipt}");
    assert!(provider.drain(&inbox).await.is_empty());
    let question = receipt["event"]["eventId"].as_str().unwrap();
    owner
        .call(
            "POST",
            &format!("/requests/{rid}/clarifications/{question}/reply"),
            json!({"text":"Any warm one"}),
            200,
        )
        .await;
    let again = provider.drain(&inbox).await;
    assert_eq!(again.len(), 1);
    assert_eq!(again[0].1["revision"], 1);
    assert!(again[0].1["eventSeq"].as_u64() > first[0].1["eventSeq"].as_u64());
}

#[tokio::test]
async fn detail_hides_an_unpublished_replacement_from_peers() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let (publisher, _) = owner.issue("publisher").await;
    let (peer, _) = owner.issue("publisher").await;
    let rid = publisher.create().await;
    let mut staged = command();
    staged["mode"] = json!("staged");
    staged["idempotencyKey"] = json!("staged");
    let hidden = peer.call("POST", "/requests", staged.clone(), 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    peer.call(
        "POST",
        &format!("/requests/{hidden}/cancel"),
        json!({"requestId":hidden,"baseRevision":1,"reason":"done","replacementRequestId":rid}),
        200,
    )
    .await;
    let error = publisher
        .call(
            "POST",
            &format!("/requests/{rid}/cancel"),
            json!({"requestId":rid,"baseRevision":1,"reason":"done",
            "replacementRequestId":hidden}),
            404,
        )
        .await;
    assert_eq!(error["code"], "not_found");
    let next = publisher.call("POST", "/requests", staged, 200).await["requestId"].clone();
    publisher
        .call(
            "POST",
            &format!("/requests/{rid}/cancel"),
            json!({"requestId":rid,"baseRevision":1,"reason":"done",
            "replacementRequestId":next}),
            200,
        )
        .await;
    let detail = |client: &Client| {
        let path = format!("/requests/{rid}");
        let client = client.clone();
        async move { client.call("GET", &path, Value::Null, 200).await["replacementRequestId"].clone() }
    };
    assert_eq!(detail(&peer).await, Value::Null);
    assert_eq!(detail(&publisher).await, next);
    assert_eq!(detail(owner).await, next);
}

#[tokio::test]
async fn unregistered_before_rotation_keeps_the_registration() {
    let provider = Arc::new(MockPushProvider::default());
    provider
        .responses
        .lock()
        .unwrap()
        .extend([unregistered(Some(0)), unregistered(Some(i64::MAX))]);
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    owner.register("aa").await;
    let rid = owner.create().await;
    assert_eq!(provider.drain(&inbox).await.len(), 1);
    let kept = owner.status().await;
    assert_eq!(kept["registered"], true);
    assert!(kept["lastApnsStatus"].is_null());
    assert_eq!(registration_column(&inbox, "last_apns_reason").await, None);
    owner.revise(&rid, 1).await;
    assert_eq!(provider.drain(&inbox).await.len(), 1);
    let gone = owner.status().await;
    assert_eq!(gone["registered"], false);
    assert_eq!(gone["lastApnsStatus"], 410);
}

async fn within<T>(work: impl Future<Output = T>) -> T {
    tokio::time::timeout(Duration::from_secs(5), work)
        .await
        .unwrap()
}

#[tokio::test]
async fn concurrent_dispatches_send_a_queued_push_once() {
    let provider = paused();
    let inbox = provider.inbox().await;
    inbox.owner.register("aa").await;
    inbox.owner.create().await;
    let (started, resume) = provider.pause.as_ref().unwrap();
    let second = async {
        started.notified().await;
        inbox.service.dispatch_pending_pushes().await.unwrap();
        resume.notify_one();
    };
    let (first, ()) =
        within(async { tokio::join!(inbox.service.dispatch_pending_pushes(), second) }).await;
    first.unwrap();
    assert_eq!(provider.drain(&inbox).await.len(), 1);
}

#[tokio::test]
async fn stalled_send_does_not_block_other_devices() {
    let release = Arc::new(Notify::new());
    let provider = Arc::new(MockPushProvider {
        stall: Mutex::new(Some(release.clone())),
        ..Default::default()
    });
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    let (other, _) = owner.issue("owner_device").await;
    owner.register("aa").await;
    other.register_with("bb", json!({"deviceId":"other"})).await;
    owner.create().await;
    let accepted = || async {
        let mut count = 0;
        for client in [owner, &other] {
            count += usize::from(client.status().await["lastApnsStatus"] == 200);
        }
        count
    };
    let unblocked = async {
        while accepted().await == 0 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert_eq!(accepted().await, 1);
        release.notify_one();
    };
    within(async { tokio::join!(provider.drain(&inbox), unblocked) }).await;
    assert_eq!(accepted().await, 2);
}

#[tokio::test]
async fn fresh_same_token_registration_outlives_an_older_unregistered_response() {
    let provider = paused();
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    owner.register("aa").await;
    owner.create().await;
    let (started, resume) = provider.pause.as_ref().unwrap();
    let refresh = async {
        started.notified().await;
        tokio::time::sleep(Duration::from_millis(5)).await;
        let invalidated = SystemTime::now().duration_since(UNIX_EPOCH).unwrap();
        tokio::time::sleep(Duration::from_millis(5)).await;
        owner
            .register_with("aa", json!({"tokenRefreshed":true}))
            .await;
        provider
            .responses
            .lock()
            .unwrap()
            .push_back(unregistered(Some(invalidated.as_millis() as i64)));
        resume.notify_one();
    };
    within(async { tokio::join!(provider.drain(&inbox), refresh) }).await;
    let status = owner.status().await;
    assert_eq!(status["registered"], true);
    assert!(status["lastApnsStatus"].is_null());
    assert_eq!(registration_column(&inbox, "last_apns_reason").await, None);
}

#[tokio::test]
async fn destination_change_resets_delivery_status() {
    let provider = Arc::new(MockPushProvider::default());
    let mut inbox = provider.inbox().await;
    let owner = &inbox.owner;
    owner.register("aa").await;
    owner.create().await;
    assert_eq!(provider.drain(&inbox).await.len(), 1);
    let initial = owner.status().await;
    assert_eq!(initial["lastApnsStatus"], 200);
    let accepted = &initial["lastApnsAcceptedAt"];
    assert!(accepted.is_string());
    let rejected = || Delivery::Response {
        status: StatusCode::BAD_REQUEST,
        reason: Some("BadDeviceToken".into()),
        timestamp_ms: None,
    };
    let reasonless = Delivery::Response {
        status: StatusCode::BAD_REQUEST,
        reason: None,
        timestamp_ms: None,
    };
    for (key, delivery, code, reason) in [
        ("rejected", rejected(), Some(400), Some("BadDeviceToken")),
        (
            "disabled",
            Delivery::Disabled,
            Some(400),
            Some("BadDeviceToken"),
        ),
        ("missing", reasonless, Some(400), None),
        ("again", rejected(), Some(400), Some("BadDeviceToken")),
        ("offline", Delivery::Unavailable, None, None),
        (
            "before-rotation",
            rejected(),
            Some(400),
            Some("BadDeviceToken"),
        ),
    ] {
        provider.responses.lock().unwrap().push_back(delivery);
        owner.create_with(key).await;
        assert_eq!(provider.drain(&inbox).await.len(), 1);
        owner.register("aa").await;
        let status = owner.status().await;
        assert_eq!(status["lastApnsStatus"], json!(code));
        assert_eq!(&status["lastApnsAcceptedAt"], accepted);
        assert!(status.get("lastApnsReason").is_none());
        assert_eq!(
            registration_column(&inbox, "last_apns_reason")
                .await
                .as_deref(),
            reason
        );
    }
    drop(inbox.service);
    drop(inbox.owner.router);
    inbox.service = Service::open_with_push_provider(
        inbox.dir.path().into(),
        "https://inbox.example".into(),
        false,
        Webhooks::PublicOnly,
        provider,
    )
    .await
    .unwrap();
    inbox.owner.router = inbox.service.router();
    let owner = &inbox.owner;
    assert_eq!(owner.status().await["lastApnsStatus"], 400);
    assert_eq!(
        registration_column(&inbox, "last_apns_reason")
            .await
            .as_deref(),
        Some("BadDeviceToken")
    );
    owner
        .register_with("aa", json!({"environment":"production"}))
        .await;
    let status = owner.status().await;
    assert!(status["lastApnsStatus"].is_null());
    assert_eq!(registration_column(&inbox, "last_apns_reason").await, None);
    assert!(status["lastApnsAcceptedAt"].is_null());
}

async fn registration_column(inbox: &Inbox, column: &'static str) -> Option<String> {
    let path = inbox.dir.path().join("meatbox.sqlite3");
    tokio::task::spawn_blocking(move || {
        rusqlite::Connection::open(path)
            .unwrap()
            .query_row(
                &format!("SELECT CAST({column} AS TEXT) FROM push_registrations"),
                [],
                |row| row.get(0),
            )
            .unwrap()
    })
    .await
    .unwrap()
}

#[tokio::test]
async fn preference_edit_cannot_revive_an_unregistered_token() {
    let provider = Arc::new(MockPushProvider::default());
    provider
        .responses
        .lock()
        .unwrap()
        .push_back(unregistered(None));
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    owner.register("aa").await;
    owner.create().await;
    assert_eq!(provider.drain(&inbox).await.len(), 1);
    owner
        .register_with(
            "aa",
            json!({"previewMode":"hidden","quietArtifactsMuted":false,
                "soundsEnabled":false,"tokenRefreshed":false}),
        )
        .await;
    let status = owner.status().await;
    assert_eq!(status["registered"], false);
    assert_eq!(status["providerStatus"], "unregistered");
    assert_eq!(registration_column(&inbox, "token_hex").await, None);
    assert!(registration_column(&inbox, "revoked_at").await.is_some());
    assert_eq!(
        registration_column(&inbox, "preview_mode").await.as_deref(),
        Some("hidden")
    );
    assert_eq!(
        registration_column(&inbox, "quiet_artifacts_muted")
            .await
            .as_deref(),
        Some("0")
    );
    owner.register("aa").await;
    assert_eq!(registration_column(&inbox, "token_hex").await, None);
    assert_eq!(
        registration_column(&inbox, "sounds_enabled")
            .await
            .as_deref(),
        Some("0")
    );
    owner
        .register_with("aa", json!({"tokenRefreshed":true}))
        .await;
    assert_eq!(owner.status().await["registered"], true);
    owner.create_with("restored").await;
    assert!(provider.drain(&inbox).await[0].1["aps"]
        .get("sound")
        .is_none());
}

#[tokio::test]
async fn late_success_cannot_overwrite_an_unregistered_response() {
    let release = Arc::new(Notify::new());
    let provider = Arc::new(MockPushProvider {
        stall: Mutex::new(Some(release.clone())),
        responses: Mutex::new(VecDeque::from([unregistered(None), ACCEPTED])),
        ..Default::default()
    });
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    owner.register("aa").await;
    owner.create_with("first").await;
    owner.create_with("second").await;
    let unregistered = async {
        while owner.status().await["lastApnsStatus"] != 410 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        release.notify_one();
    };
    within(async { tokio::join!(provider.drain(&inbox), unregistered) }).await;
    assert_eq!(provider.expiries.lock().unwrap().len(), 2);
    let status = owner.status().await;
    assert_eq!(status["registered"], false);
    assert_eq!(status["lastApnsStatus"], 410);
    assert_eq!(
        registration_column(&inbox, "last_apns_reason")
            .await
            .as_deref(),
        Some("Unregistered")
    );
    assert_eq!(registration_column(&inbox, "token_hex").await, None);
    assert!(registration_column(&inbox, "revoked_at").await.is_some());
}

#[tokio::test]
async fn expiring_decisions_carry_their_apns_expiration() {
    let provider = Arc::new(MockPushProvider::default());
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    owner.register("aa").await;
    let mut expiring = command();
    expiring["expiresAt"] = json!("2099-01-01T00:00:00.5Z");
    owner.call("POST", "/requests", expiring, 200).await;
    owner.create_with("open-ended").await;
    assert_eq!(provider.drain(&inbox).await.len(), 2);
    assert_eq!(
        *provider.expiries.lock().unwrap(),
        [Some(4_070_908_800), None]
    );
}

async fn push_rows(inbox: &Inbox, table: &'static str, credential: &str) -> i64 {
    let path = inbox.dir.path().join("meatbox.sqlite3");
    let credential = credential.to_owned();
    tokio::task::spawn_blocking(move || {
        rusqlite::Connection::open(path)
            .unwrap()
            .query_row(
                &format!("SELECT count(*) FROM {table} WHERE credential_id=?"),
                [credential],
                |row| row.get(0),
            )
            .unwrap()
    })
    .await
    .unwrap()
}

#[tokio::test]
async fn re_paired_device_supersedes_its_earlier_credentials_registration() {
    let provider = Arc::new(MockPushProvider::default());
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    let (first, first_id) = owner.issue("owner_device").await;
    let (other, other_id) = owner.issue("owner_device").await;
    let (second, second_id) = owner.issue("owner_device").await;
    let register = |device: &'static str, token: &'static str| json!({"deviceId":device,"platform":"ios","environment":"sandbox","tokenHex":token});
    first
        .call("PUT", "/devices/push", register("dev-1", "aa"), 204)
        .await;
    other
        .call("PUT", "/devices/push", register("dev-2", "cc"), 204)
        .await;
    let rid = owner.create().await;
    first.review(Some(&rid), 120, 204).await;
    owner.create_with("queued").await;
    for id in [&first_id, &other_id] {
        assert!(push_rows(&inbox, "push_deliveries", id).await > 0);
    }
    assert_eq!(push_rows(&inbox, "push_active_reviews", &first_id).await, 1);

    for blank in ["", "%20"] {
        second
            .call(
                "DELETE",
                &format!("/devices/push?deviceId={blank}"),
                Value::Null,
                400,
            )
            .await;
    }
    second
        .call("DELETE", "/devices/push?deviceId=dev-1", Value::Null, 204)
        .await;

    for table in [
        "push_registrations",
        "push_active_reviews",
        "push_deliveries",
    ] {
        assert_eq!(push_rows(&inbox, table, &first_id).await, 0, "{table}");
    }
    assert_eq!(push_rows(&inbox, "push_registrations", &other_id).await, 1);
    assert!(push_rows(&inbox, "push_deliveries", &other_id).await > 0);
    assert_eq!(first.status().await["registered"], false);
    assert_eq!(other.status().await["registered"], true);

    first
        .call("PUT", "/devices/push", register("dev-1", "aa"), 204)
        .await;
    second
        .call("PUT", "/devices/push", register("dev-1", "bb"), 204)
        .await;
    assert_eq!(push_rows(&inbox, "push_registrations", &first_id).await, 0);
    assert_eq!(push_rows(&inbox, "push_registrations", &second_id).await, 1);
    assert_eq!(push_rows(&inbox, "push_registrations", &other_id).await, 1);

    first
        .call("PUT", "/devices/push", register("dev-4", "dd"), 204)
        .await;
    second
        .call("DELETE", "/devices/push", Value::Null, 204)
        .await;
    assert_eq!(push_rows(&inbox, "push_registrations", &second_id).await, 0);
    assert_eq!(push_rows(&inbox, "push_registrations", &first_id).await, 1);
    assert_eq!(push_rows(&inbox, "push_registrations", &other_id).await, 1);
}

fn is_clear(payload: &Value) -> bool {
    payload["aps"]["content-available"] == 1 && payload["aps"].get("alert").is_none()
}

async fn two_devices(provider: &Arc<MockPushProvider>) -> (Inbox, Client, Client) {
    let inbox = provider.inbox().await;
    let (other, _) = inbox.owner.issue("owner_device").await;
    let (publisher, _) = inbox.owner.issue("publisher").await;
    inbox.owner.register("aa").await;
    other.register_with("bb", json!({"deviceId":"other"})).await;
    (inbox, other, publisher)
}

async fn cancel(client: &Client, rid: &str, extra: Value) {
    let mut body = json!({"requestId":rid,"baseRevision":1,"reason":"done"});
    body.as_object_mut()
        .unwrap()
        .extend(extra.as_object().unwrap().clone());
    client
        .call("POST", &format!("/requests/{rid}/cancel"), body, 200)
        .await;
}

async fn ask(client: &Client, rid: &str) -> String {
    let body = json!({"requestId":rid,"baseRevision":1,"text":"Which shade?"});
    let (status, receipt) = client
        .send(
            "POST",
            &format!("/requests/{rid}/clarifications"),
            Body::from(body.to_string()),
            &[("idempotency-key", "ask-1")],
        )
        .await;
    assert_eq!(status, 200, "{receipt}");
    receipt["event"]["eventId"].as_str().unwrap().to_owned()
}

fn soon(ms: i64) -> String {
    (time::OffsetDateTime::now_utc() + time::Duration::milliseconds(ms))
        .format(&time::format_description::well_known::Rfc3339)
        .unwrap()
}

async fn create_expiring(client: &Client, key: &str, ms: i64) -> String {
    let mut input = command();
    input["idempotencyKey"] = json!(key);
    input["expiresAt"] = json!(soon(ms));
    client.call("POST", "/requests", input, 200).await["requestId"]
        .as_str()
        .unwrap()
        .into()
}

async fn state(client: &Client, rid: &str) -> Value {
    client
        .call("GET", &format!("/requests/{rid}"), Value::Null, 200)
        .await["request"]["revision"]["state"]
        .clone()
}

async fn settle(kind: &str) {
    let provider = Arc::new(MockPushProvider::default());
    let (inbox, _other, publisher) = two_devices(&provider).await;
    let owner = &inbox.owner;
    let rid = publisher.create().await;
    let next = publisher.create_with("stays-open").await;
    assert_eq!(provider.drain(&inbox).await.len(), 4);
    let expected: &[&str] = match kind {
        "answered" => {
            owner
                .call(
                    "POST",
                    &format!("/requests/{rid}/answer"),
                    submission(&rid),
                    200,
                )
                .await;
            &["bb"]
        }
        "ask" => {
            ask(owner, &rid).await;
            &["bb"]
        }
        "cancelled" => {
            cancel(&publisher, &rid, json!({})).await;
            &["aa", "bb"]
        }
        "superseded" => {
            cancel(&publisher, &rid, json!({"replacementRequestId":next})).await;
            &["aa", "bb"]
        }
        _ => {
            cancel(&publisher, &rid, json!({"handledElsewhere":true})).await;
            &["aa", "bb"]
        }
    };
    let mut sent = provider.drain(&inbox).await;
    sent.sort_by(|a, b| a.0.cmp(&b.0));
    let page = owner.call("GET", "/sync?cursor=0", Value::Null, 200).await;
    let seq = page["changes"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|c| c["request"]["identity"]["requestId"] == rid.as_str())
        .map(|c| c["seq"].as_u64().unwrap())
        .max()
        .unwrap();
    let current = owner
        .call("GET", &format!("/requests/{rid}"), Value::Null, 200)
        .await["request"]
        .clone();
    assert_eq!(
        sent.iter().map(|p| p.0.as_str()).collect::<Vec<_>>(),
        expected
    );
    for (_, payload) in &sent {
        assert_eq!(
            payload,
            &json!({"aps":{"badge":1,"content-available":1},
                "accountId":current["authority"]["recipientId"],"requestId":rid,"revision":1,
                "eventSeq":seq,"updatedAt":current["revision"]["updatedAt"]})
        );
    }
    let expiries = provider.expiries.lock().unwrap().clone();
    assert!(expiries[..4].iter().all(Option::is_none));
    assert!(expiries[4..].iter().all(|expiry| *expiry == Some(0)));
    assert!(provider.drain(&inbox).await.is_empty());
}

#[tokio::test]
async fn answered_card_clears_other_devices() {
    settle("answered").await
}
#[tokio::test]
async fn cancelled_card_clears_every_device() {
    settle("cancelled").await
}
#[tokio::test]
async fn superseded_card_clears_every_device() {
    settle("superseded").await
}
#[tokio::test]
async fn card_handled_elsewhere_clears_every_device() {
    settle("handledElsewhere").await
}
#[tokio::test]
async fn card_waiting_for_reply_clears_other_devices() {
    settle("ask").await
}

#[tokio::test]
async fn waiting_and_staged_cancellations_send_no_clear() {
    let provider = Arc::new(MockPushProvider::default());
    let (inbox, _other, publisher) = two_devices(&provider).await;
    let rid = publisher.create().await;
    provider.drain(&inbox).await;
    ask(&inbox.owner, &rid).await;
    assert_eq!(provider.drain(&inbox).await.len(), 1);
    cancel(&publisher, &rid, json!({})).await;
    assert!(provider.drain(&inbox).await.is_empty());
    let mut staged = command();
    staged["mode"] = json!("staged");
    staged["idempotencyKey"] = json!("staged");
    let hidden = publisher.call("POST", "/requests", staged, 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    cancel(&publisher, &hidden, json!({})).await;
    assert!(provider.drain(&inbox).await.is_empty());
}

#[tokio::test]
async fn cancelled_artifact_clears_only_unmuted_devices() {
    let provider = Arc::new(MockPushProvider::default());
    let (inbox, other, publisher) = two_devices(&provider).await;
    inbox
        .owner
        .register_with("aa", json!({"quietArtifactsMuted":false}))
        .await;
    other
        .register_with("bb", json!({"deviceId":"other","quietArtifactsMuted":true}))
        .await;
    let mut artifact = command();
    artifact["interaction"] = json!({"kind":"artifact","whatChanged":"Private evidence"});
    let rid = publisher.call("POST", "/requests", artifact, 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(provider.drain(&inbox).await.len(), 1);
    cancel(&publisher, &rid, json!({})).await;
    let sent = provider.drain(&inbox).await;
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0].0, "aa");
    assert!(is_clear(&sent[0].1));
}

#[tokio::test]
async fn expired_card_is_saved_and_cleared() {
    let provider = Arc::new(MockPushProvider::default());
    let (inbox, _other, publisher) = two_devices(&provider).await;
    let owner = &inbox.owner;
    let rid = create_expiring(&publisher, "short", 1500).await;
    publisher.create_with("stays-open").await;
    assert_eq!(provider.drain(&inbox).await.len(), 4);
    let before = owner.call("GET", "/sync/snapshot", Value::Null, 200).await["cursor"].clone();
    tokio::time::sleep(Duration::from_millis(1700)).await;
    let sent = provider.drain(&inbox).await;
    assert_eq!(sent.len(), 2);
    assert!(sent
        .iter()
        .all(|p| is_clear(&p.1) && p.1["aps"]["badge"] == 1 && p.1["requestId"] == rid));
    let page = owner
        .call("GET", &format!("/sync?cursor={before}"), Value::Null, 200)
        .await;
    assert_eq!(page["changes"].as_array().unwrap().len(), 1, "{page}");
    assert_eq!(
        page["changes"][0]["request"]["revision"]["state"],
        "expired"
    );
    assert_eq!(state(owner, &rid).await, "expired");
    let error = owner
        .call(
            "POST",
            &format!("/requests/{rid}/answer"),
            submission(&rid),
            409,
        )
        .await;
    assert_eq!(error["code"], "expired");
}

#[tokio::test]
async fn waiting_card_expires_without_a_second_clear() {
    let provider = Arc::new(MockPushProvider::default());
    let (inbox, _other, publisher) = two_devices(&provider).await;
    let rid = create_expiring(&publisher, "short", 1500).await;
    provider.drain(&inbox).await;
    let question = ask(&inbox.owner, &rid).await;
    assert_eq!(provider.drain(&inbox).await.len(), 1);
    tokio::time::sleep(Duration::from_millis(1700)).await;
    assert!(provider.drain(&inbox).await.is_empty());
    assert_eq!(state(&inbox.owner, &rid).await, "expired");
    let error = publisher
        .call(
            "POST",
            &format!("/requests/{rid}/clarifications/{question}/reply"),
            json!({"text":"late"}),
            409,
        )
        .await;
    assert_eq!(error["code"], "expired");
}

#[tokio::test]
async fn running_server_clears_a_card_when_it_expires() {
    let provider = Arc::new(MockPushProvider::default());
    let (inbox, _other, publisher) = two_devices(&provider).await;
    let mut far = command();
    far["idempotencyKey"] = json!("far");
    far["expiresAt"] = json!("2099-01-01T00:00:00Z");
    publisher.call("POST", "/requests", far, 200).await;
    let Inbox {
        service,
        owner,
        dir: _dir,
    } = inbox;
    let (stop, stopped) = tokio::sync::oneshot::channel::<()>();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let server = tokio::spawn(service.serve(listener, async {
        let _ = stopped.await;
    }));
    let rid = create_expiring(&publisher, "short", 1500).await;
    let begun = std::time::Instant::now();
    within(async {
        loop {
            let clears = provider
                .pending
                .lock()
                .unwrap()
                .iter()
                .filter(|p| is_clear(&p.1) && p.1["requestId"] == rid)
                .count();
            if clears == 2 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await;
    assert!(begun.elapsed() >= Duration::from_millis(1300));
    assert_eq!(state(&owner, &rid).await, "expired");
    stop.send(()).unwrap();
    server.await.unwrap().unwrap();
}

#[tokio::test]
async fn card_settled_before_send_never_alerts() {
    let provider = Arc::new(MockPushProvider::default());
    let (inbox, _other, publisher) = two_devices(&provider).await;
    let rid = publisher.create().await;
    inbox
        .owner
        .call(
            "POST",
            &format!("/requests/{rid}/answer"),
            submission(&rid),
            200,
        )
        .await;
    let sent = provider.drain(&inbox).await;
    assert!(sent.iter().all(|p| p.1["aps"].get("alert").is_none()));
    assert_eq!(sent.len(), 1);
}

#[tokio::test]
async fn reply_drops_the_queued_clear() {
    let provider = Arc::new(MockPushProvider::default());
    let (inbox, _other, publisher) = two_devices(&provider).await;
    let rid = publisher.create().await;
    provider.drain(&inbox).await;
    let question = ask(&inbox.owner, &rid).await;
    publisher
        .call(
            "POST",
            &format!("/requests/{rid}/clarifications/{question}/reply"),
            json!({"text":"warm"}),
            200,
        )
        .await;
    let sent = provider.drain(&inbox).await;
    assert_eq!(sent.len(), 2);
    assert!(sent
        .iter()
        .all(|p| p.1["aps"]["alert"].is_object() && !is_clear(&p.1)));
}

#[tokio::test]
async fn in_flight_clear_precedes_the_newer_alert() {
    let provider = Arc::new(MockPushProvider::default());
    let (inbox, _other, publisher) = two_devices(&provider).await;
    let rid = publisher.create().await;
    provider.drain(&inbox).await;
    let release = Arc::new(Notify::new());
    *provider.stall.lock().unwrap() = Some(release.clone());
    let question = ask(&inbox.owner, &rid).await;
    let act = async {
        while provider.pending.lock().unwrap().is_empty() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        publisher
            .call(
                "POST",
                &format!("/requests/{rid}/clarifications/{question}/reply"),
                json!({"text":"warm"}),
                200,
            )
            .await;
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert!(provider
            .pending
            .lock()
            .unwrap()
            .iter()
            .filter(|p| p.0 == "bb")
            .all(|p| is_clear(&p.1)));
        release.notify_one();
    };
    within(async {
        tokio::join!(inbox.service.dispatch_pending_pushes(), act)
            .0
            .unwrap()
    })
    .await;
    let sent = provider.pending.lock().unwrap().clone();
    let bb: Vec<bool> = sent
        .iter()
        .filter(|p| p.0 == "bb")
        .map(|p| is_clear(&p.1))
        .collect();
    assert_eq!(bb, [true, false]);
}

#[tokio::test]
async fn in_flight_alert_keeps_the_later_clear() {
    let provider = Arc::new(MockPushProvider::default());
    let release = Arc::new(Notify::new());
    *provider.stall.lock().unwrap() = Some(release.clone());
    let inbox = provider.inbox().await;
    let (other, _) = inbox.owner.issue("owner_device").await;
    other.register_with("bb", json!({"deviceId":"other"})).await;
    let rid = inbox.owner.create().await;
    let act = async {
        while provider.pending.lock().unwrap().is_empty() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        inbox
            .owner
            .call(
                "POST",
                &format!("/requests/{rid}/answer"),
                submission(&rid),
                200,
            )
            .await;
        tokio::time::sleep(Duration::from_millis(200)).await;
        assert_eq!(provider.pending.lock().unwrap().len(), 1);
        release.notify_one();
    };
    within(async {
        tokio::join!(inbox.service.dispatch_pending_pushes(), act)
            .0
            .unwrap()
    })
    .await;
    let kinds: Vec<bool> = provider
        .pending
        .lock()
        .unwrap()
        .iter()
        .map(|p| is_clear(&p.1))
        .collect();
    assert_eq!(kinds, [false, true]);
}
