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
    sync::{Arc, Mutex},
};
use support::*;
use tokio::sync::Notify;

#[derive(Default)]
struct MockPushProvider {
    pause: Option<(Notify, Notify)>,
    responses: Mutex<VecDeque<StatusCode>>,
    pending: Mutex<Vec<(String, Value)>>,
}

impl PushProvider for MockPushProvider {
    fn send<'a>(&'a self, job: &'a Notification) -> BoxFuture<'a, Delivery> {
        Box::pin(async move {
            self.pending
                .lock()
                .unwrap()
                .push((job.token_hex.clone(), job.payload.clone()));
            if let Some((started, resume)) = &self.pause {
                started.notify_one();
                resume.notified().await;
            }
            Delivery::Response(
                self.responses
                    .lock()
                    .unwrap()
                    .pop_front()
                    .unwrap_or(StatusCode::OK),
            )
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
                        reading = op % 7 == 3 && token.is_some();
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
                }
                assert_eq!(owner.status().await["registered"], token.is_some());
            }
        });
}

#[tokio::test]
async fn generic_badge_cursor_and_reordered_delivery() {
    let provider = Arc::new(MockPushProvider::default());
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    owner.register("Aa").await;
    let rid = owner.create().await;
    assert_eq!(rid, owner.create().await);
    let snapshot = owner.call("GET", "/sync/snapshot", Value::Null, 200).await;
    let account = &snapshot["requests"][0]["authority"]["recipientId"];
    let mut artifact = command();
    artifact["idempotencyKey"] = json!("quiet");
    artifact["interaction"] = json!({"kind":"artifact","whatChanged":"Private evidence"});
    owner.call("POST", "/requests", artifact, 200).await;
    let mut second = command();
    second["idempotencyKey"] = json!("second");
    owner.call("POST", "/requests", second, 200).await;
    let mut pushes = provider.drain(&inbox).await;
    assert_eq!(pushes.len(), 2);
    let newest = pushes.pop().unwrap().1;
    let (token, first) = pushes.pop().unwrap();
    assert_eq!(token, "aa");
    assert!(newest["eventSeq"].as_u64() > first["eventSeq"].as_u64());
    assert_eq!(
        first,
        json!({"accountId":account,"requestId":rid,"revision":1,
        "eventSeq":snapshot["cursor"],"aps":{"alert":{"title":"Meatbox",
        "body":"New decision waiting"},"badge":2,"interruption-level":"active"}})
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
        StatusCode::SERVICE_UNAVAILABLE,
        StatusCode::OK,
        StatusCode::GONE,
    ]);
    let inbox = provider.inbox().await;
    let owner = &inbox.owner;
    owner.register("aa").await;
    let rid = owner.create().await;
    owner.register("bb").await;
    assert_eq!(provider.drain(&inbox).await[0].0, "bb");
    let failed = owner.status().await;
    assert_eq!(failed["lastApnsStatus"], 503);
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
        responses: Mutex::new(VecDeque::from([StatusCode::GONE])),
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
    owner.revise(rid, 1).await;
    resume.notify_one();
    assert_eq!(provider.drain(&inbox).await[0].0, "bb");
}
