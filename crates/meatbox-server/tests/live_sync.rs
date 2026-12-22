mod support;

use axum::http::StatusCode;
use futures_util::future::BoxFuture;
use meatbox_server::{
    push::{Delivery, Notification, PushProvider},
    Service, Webhooks,
};
use serde_json::{json, Value};
use std::{sync::Arc, time::Duration};
use support::*;
use tokio::{
    sync::{mpsc, oneshot, Notify},
    time::timeout,
};

const EVENTS: &str = "/sync/events";

struct Provider {
    sent: mpsc::UnboundedSender<String>,
    release: Notify,
}

impl PushProvider for Provider {
    fn send<'a>(&'a self, job: &'a Notification) -> BoxFuture<'a, Delivery> {
        Box::pin(async move {
            self.sent.send(job.token_hex.clone()).unwrap();
            if job.token_hex == "bb" {
                self.release.notified().await;
            }
            Delivery::Response(StatusCode::OK)
        })
    }
}

async fn registered() -> (Inbox, Arc<Provider>, mpsc::UnboundedReceiver<String>) {
    let dir = tempfile::tempdir().unwrap();
    let (sent, receiver) = mpsc::unbounded_channel();
    let provider = Arc::new(Provider {
        sent,
        release: Notify::new(),
    });
    let service = Service::open_with_push_provider(
        dir.path().into(),
        "https://inbox.example".into(),
        true,
        Webhooks::PublicOnly,
        provider.clone(),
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
    owner.register("macos", "aa").await;
    (
        Inbox {
            service,
            owner,
            dir,
        },
        provider,
        receiver,
    )
}

impl Client {
    async fn register(&self, platform: &str, token: &str) {
        self.call(
            "PUT",
            "/devices/push",
            json!({"deviceId":platform,"platform":platform,
            "environment":"sandbox","tokenHex":token}),
            204,
        )
        .await;
    }

    async fn issue(&self, kind: &str) -> Self {
        let row = self
            .call(
                "POST",
                "/credentials",
                json!({"credentialKind":kind,
            "allowAllProjects":true,"label":"device","allowedOperations":["*"]}),
                201,
            )
            .await;
        Self {
            router: self.router.clone(),
            token: row["token"].as_str().unwrap().into(),
        }
    }

    async fn lease(&self, body: Value) -> Value {
        self.call("PUT", EVENTS, body, 200).await
    }

    async fn release(&self, sid: &str) {
        self.call(
            "DELETE",
            &format!("{EVENTS}?sessionId={sid}"),
            Value::Null,
            204,
        )
        .await;
    }

    async fn poll(&self, lease: &Value, wait: u64) -> Value {
        let id = lease["sessionId"].as_str().unwrap();
        let seq = &lease["startSeq"];
        let url = format!("{EVENTS}?sessionId={id}&cursor={seq}&afterSeq={seq}&waitSeconds={wait}");
        self.call("GET", &url, Value::Null, 200).await
    }
}

fn queued(inbox: &Inbox) -> i64 {
    rusqlite::Connection::open(inbox.dir.path().join("meatbox.sqlite3"))
        .unwrap()
        .query_row("SELECT count(*) FROM push_deliveries", [], |row| row.get(0))
        .unwrap()
}

#[tokio::test]
async fn owner_only_publications_without_push() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let publisher = owner.issue("publisher").await;
    for (method, path) in [
        ("GET", "/sync/events?sessionId=x&cursor=0&afterSeq=0"),
        ("PUT", EVENTS),
        ("DELETE", "/sync/events?sessionId=x"),
    ] {
        publisher.call(method, path, json!({}), 403).await;
    }
    for input in [
        json!({"ackSeq":0}),
        json!({"leaseSeconds":0}),
        json!({"leaseSeconds":121}),
    ] {
        owner.call("PUT", EVENTS, input, 400).await;
    }
    owner.create().await;
    let lease = owner.lease(json!({})).await;
    assert_eq!(lease["pushActive"], false);
    assert_eq!(owner.poll(&lease, 0).await["changed"], false);
    let (poll, rid) = tokio::join!(owner.poll(&lease, 25), owner.create_with("new"));
    assert_eq!(poll["changed"], true);
    assert_eq!(poll["pushActive"], false);
    let rows = poll["publications"].as_array().unwrap();
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0]["requestId"], rid);
    assert_eq!(rows[0]["revision"], 1);
    assert!(rows[0]["updatedAt"].is_string());
    let sid = lease["sessionId"].as_str().unwrap();
    let cursor = &rows[0]["eventSeq"];
    let url = format!("{EVENTS}?sessionId={sid}&cursor={cursor}&afterSeq=0&waitSeconds=0");
    assert_eq!(owner.call("GET", &url, Value::Null, 200).await, poll);
    owner
        .call(
            "PUT",
            EVENTS,
            json!({"sessionId":sid,"ackSeq":u64::MAX}),
            400,
        )
        .await;
    owner
        .call(
            "POST",
            &format!("/requests/{rid}/answer"),
            submission(&rid),
            200,
        )
        .await;
    assert_eq!(owner.poll(&lease, 0).await["publications"], json!([]));
    let db = rusqlite::Connection::open(inbox.dir.path().join("meatbox.sqlite3")).unwrap();
    db.execute("UPDATE live_sync_leases SET lease_expires_at_ms=0", [])
        .unwrap();
    let late = owner
        .lease(json!({"sessionId":lease["sessionId"],
        "ackSeq":rows[0]["eventSeq"]}))
        .await;
    assert_eq!(late["pushActive"], false);
    assert_eq!(late["leaseActive"], false);
    assert_eq!(late["grantedThroughSeq"], lease["startSeq"]);
}

#[tokio::test]
async fn ready_range_removes_only_granted_push_and_replays_after_expiry() {
    let (inbox, _, mut sent) = registered().await;
    let owner = &inbox.owner;
    let lease = owner.lease(json!({})).await;
    let id = &lease["sessionId"];
    let (poll, _) = tokio::join!(owner.poll(&lease, 25), owner.create());
    assert_eq!(poll["pushActive"], true);
    let seq = &poll["publications"][0]["eventSeq"];
    owner.create_with("second").await;
    inbox.service.dispatch_pending_pushes().await.unwrap();
    assert_eq!(queued(&inbox), 2);
    assert!(sent.try_recv().is_err());
    let heartbeat = owner
        .lease(json!({"sessionId":id,"leaseSeconds":120}))
        .await;
    assert_eq!(heartbeat["leaseExpiresAtMs"], lease["leaseExpiresAtMs"]);
    let ready = json!({"sessionId":id,"ackSeq":seq});
    let ack = owner.lease(ready.clone()).await;
    assert_eq!(ack["grantedThroughSeq"], *seq);
    assert_eq!(ack["leaseExpiresAtMs"], lease["leaseExpiresAtMs"]);
    assert_eq!(queued(&inbox), 1);
    assert_eq!(owner.lease(ready.clone()).await, ack);
    let db = rusqlite::Connection::open(inbox.dir.path().join("meatbox.sqlite3")).unwrap();
    db.execute("UPDATE live_sync_leases SET lease_expires_at_ms=0", [])
        .unwrap();
    inbox.service.dispatch_pending_pushes().await.unwrap();
    assert_eq!(sent.try_recv().unwrap(), "aa");
    let retry = owner.lease(ready).await;
    assert_eq!(retry["leaseActive"], false);
    assert_eq!(retry["grantedThroughSeq"], *seq);
    assert_eq!(retry["pushActive"], true);
}

#[tokio::test]
async fn replacement_releases_old_hold_and_rejects_stale_writes() {
    let (inbox, _, mut sent) = registered().await;
    let owner = &inbox.owner;
    let old = owner.lease(json!({})).await;
    owner.create().await;
    let next = owner.lease(json!({})).await;
    owner.create_with("next").await;
    let stale = owner.lease(json!({"sessionId":old["sessionId"]})).await;
    assert_eq!(stale["leaseActive"], false);
    assert_eq!(stale["grantedThroughSeq"], 0);
    owner.release(old["sessionId"].as_str().unwrap()).await;
    assert_eq!(owner.poll(&old, 25).await["leaseActive"], false);
    assert_eq!(owner.poll(&next, 0).await["leaseActive"], true);
    inbox.service.dispatch_pending_pushes().await.unwrap();
    assert_eq!(sent.try_recv().unwrap(), "aa");
    assert_eq!(queued(&inbox), 1);
    owner.release(next["sessionId"].as_str().unwrap()).await;
    inbox.service.dispatch_pending_pushes().await.unwrap();
    assert_eq!(sent.try_recv().unwrap(), "aa");
    assert_eq!(queued(&inbox), 0);
}

#[tokio::test]
async fn dispatch_wakes_on_release_or_expiry_even_during_an_unrelated_send() {
    for (release, stall) in [(true, false), (false, false), (false, true)] {
        let (inbox, provider, mut sent) = registered().await;
        let owner = &inbox.owner;
        if stall {
            owner
                .issue("owner_device")
                .await
                .register("ios", "bb")
                .await;
        }
        let lease = owner
            .lease(json!({"leaseSeconds":if release { 120 } else { 1 }}))
            .await;
        let (stop, stopped) = oneshot::channel();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let server = tokio::spawn(
            inbox
                .service
                .serve(listener, async { stopped.await.unwrap() }),
        );
        owner.create().await;
        let seq = owner.poll(&lease, 0).await["publications"][0]["eventSeq"].clone();
        if stall {
            assert_eq!(
                timeout(Duration::from_secs(5), sent.recv())
                    .await
                    .unwrap()
                    .unwrap(),
                "bb"
            );
        }
        if release {
            owner.release(lease["sessionId"].as_str().unwrap()).await;
        }
        assert_eq!(
            timeout(Duration::from_secs(5), sent.recv())
                .await
                .unwrap()
                .unwrap(),
            "aa"
        );
        let late = owner
            .lease(json!({"sessionId":lease["sessionId"],"ackSeq":seq}))
            .await;
        assert_eq!(late["leaseActive"], false);
        assert_eq!(late["pushActive"], true);
        assert!(late["grantedThroughSeq"].as_u64().unwrap() < seq.as_u64().unwrap());
        provider.release.notify_one();
        stop.send(()).unwrap();
        server.await.unwrap().unwrap();
    }
}
