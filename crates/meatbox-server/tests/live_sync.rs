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

const WAIT: &str = "/sync/wait";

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

    async fn wait(&self, id: &str, cursor: u64, seen: u64, seconds: u64) -> Value {
        self.call(
            "POST",
            WAIT,
            json!({"connectionId":id, "cursor":cursor,
            "seenSeq":seen, "waitSeconds":seconds}),
            200,
        )
        .await["publications"]
            .take()
    }

    async fn release(&self, id: &str) {
        self.call(
            "DELETE",
            &format!("{WAIT}?connectionId={id}"),
            Value::Null,
            204,
        )
        .await;
    }
}

fn db(inbox: &Inbox) -> rusqlite::Connection {
    rusqlite::Connection::open(inbox.dir.path().join("meatbox.sqlite3")).unwrap()
}

fn deadlines(inbox: &Inbox) -> Vec<i64> {
    db(inbox)
        .prepare("SELECT not_before_ms FROM push_deliveries ORDER BY event_seq")
        .unwrap()
        .query_map([], |row| row.get(0))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap()
}

#[tokio::test]
async fn only_owners_can_wait_handle_or_release() {
    let inbox = Inbox::open().await;
    let publisher = inbox.owner.issue("publisher").await;
    let wait = json!({"connectionId":"a","cursor":0,"seenSeq":0,"waitSeconds":0});
    publisher.call("POST", WAIT, wait.clone(), 403).await;
    publisher
        .call("POST", "/sync/handled", json!({"eventSeqs":[1]}), 403)
        .await;
    publisher
        .call("DELETE", "/sync/wait?connectionId=a", Value::Null, 403)
        .await;
    let mut invalid = wait;
    invalid["waitSeconds"] = json!(26);
    inbox.owner.call("POST", WAIT, invalid, 400).await;
}

#[tokio::test]
async fn parked_wait_wakes_on_publish_without_a_push_registration() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let cursor = owner.call("GET", "/sync/snapshot", Value::Null, 200).await["cursor"]
        .as_u64()
        .unwrap();
    let client = owner.clone();
    let parked = tokio::spawn(async move { client.wait("mac", cursor, cursor, 25).await });
    let conn = db(&inbox);
    while !conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM live_sync_connections)",
            [],
            |row| row.get::<_, bool>(0),
        )
        .unwrap()
    {
        tokio::task::yield_now().await;
    }
    let rid = owner.create().await;
    let rows = timeout(Duration::from_secs(5), parked)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(rows.as_array().unwrap().len(), 1);
    assert_eq!(rows[0]["requestId"], rid);
    assert_eq!(rows[0]["revision"], 1);
    assert!(rows[0]["updatedAt"].is_string());
    assert_eq!(rows[0]["owner"], "app");
    assert!(rows[0].get("remainingMs").is_none());
    let seq = rows[0]["eventSeq"].as_u64().unwrap();
    assert_eq!(
        timeout(Duration::from_secs(5), owner.wait("mac", seq, cursor, 25))
            .await
            .unwrap(),
        rows
    );
    assert_eq!(owner.wait("mac", seq, seq, 0).await, json!([]));
    owner
        .call(
            "POST",
            &format!("/requests/{rid}/answer"),
            submission(&rid),
            200,
        )
        .await;
    assert_eq!(owner.wait("mac", seq, cursor, 0).await, json!([]));
}

#[tokio::test]
async fn handled_removes_only_the_named_delivery_without_extending_the_other() {
    let (inbox, _, mut sent) = registered().await;
    let owner = &inbox.owner;
    owner.wait("mac", 0, 0, 0).await;
    owner.create().await;
    owner.create_with("second").await;
    let queued = deadlines(&inbox);
    let rows = owner.wait("mac", 0, 0, 25).await;
    assert_eq!(rows[0]["owner"], "app");
    assert!((1..=20000).contains(&rows[0]["remainingMs"].as_i64().unwrap()));
    assert!(rows[0]["eventSeq"].as_u64() < rows[1]["eventSeq"].as_u64());
    inbox.service.dispatch_pending_pushes().await.unwrap();
    assert_eq!(deadlines(&inbox), queued);
    assert!(sent.try_recv().is_err());
    owner
        .call(
            "POST",
            "/sync/handled",
            json!({"eventSeqs":[rows[1]["eventSeq"]]}),
            204,
        )
        .await;
    assert_eq!(deadlines(&inbox), [queued[0]]);
    owner.release("mac").await;
    assert_eq!(deadlines(&inbox), [0]);
    inbox.service.dispatch_pending_pushes().await.unwrap();
    assert_eq!(sent.try_recv().unwrap(), "aa");
    assert!(deadlines(&inbox).is_empty());
}

#[tokio::test]
async fn connecting_does_not_delay_an_existing_push_or_announce_it_again() {
    let (inbox, _, mut sent) = registered().await;
    let owner = &inbox.owner;
    owner.create().await;
    assert_eq!(deadlines(&inbox), [0]);
    let rows = owner.wait("mac", 0, 0, 0).await;
    assert_eq!(rows[0]["owner"], "apns");
    assert!(rows[0].get("remainingMs").is_none());
    inbox.service.dispatch_pending_pushes().await.unwrap();
    assert_eq!(sent.try_recv().unwrap(), "aa");
    assert_eq!(owner.wait("mac", 0, 0, 0).await, rows);
}

#[tokio::test]
async fn replacement_releases_old_push_and_ignores_late_release() {
    let (inbox, _, mut sent) = registered().await;
    let owner = &inbox.owner;
    owner.wait("old", 0, 0, 0).await;
    owner.create().await;
    assert!(deadlines(&inbox)[0] > 0);
    assert_eq!(owner.wait("new", 0, 0, 0).await[0]["owner"], "apns");
    owner.create_with("next").await;
    let queued = deadlines(&inbox);
    assert_eq!(queued[0], 0);
    assert!(queued[1] > 0);
    owner.release("old").await;
    assert_eq!(deadlines(&inbox), queued);
    inbox.service.dispatch_pending_pushes().await.unwrap();
    assert_eq!(sent.try_recv().unwrap(), "aa");
    assert_eq!(deadlines(&inbox), [queued[1]]);
    owner.release("new").await;
    assert_eq!(deadlines(&inbox), [0]);
}

#[tokio::test]
async fn dispatch_wakes_without_writes_even_during_an_unrelated_send() {
    let (inbox, provider, mut sent) = registered().await;
    let owner = &inbox.owner;
    owner
        .issue("owner_device")
        .await
        .register("ios", "bb")
        .await;
    owner.wait("mac", 0, 0, 0).await;
    let (stop, stopped) = oneshot::channel();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let server = tokio::spawn(
        inbox
            .service
            .serve(listener, async { stopped.await.unwrap() }),
    );
    let start = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis();
    owner.create().await;
    assert_eq!(
        timeout(Duration::from_secs(5), sent.recv())
            .await
            .unwrap()
            .unwrap(),
        "bb"
    );
    assert_eq!(
        timeout(Duration::from_secs(25), sent.recv())
            .await
            .unwrap()
            .unwrap(),
        "aa"
    );
    let delivered = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis();
    assert!(delivered >= start + 20000);
    provider.release.notify_one();
    stop.send(()).unwrap();
    server.await.unwrap().unwrap();
}

#[tokio::test]
async fn migrates_a_version_ten_database_and_publishes() {
    let Inbox {
        service,
        owner,
        dir,
    } = Inbox::open().await;
    let token = owner.token;
    drop(owner.router);
    drop(service);
    let conn = rusqlite::Connection::open(dir.path().join("meatbox.sqlite3")).unwrap();
    conn.execute_batch(
        "DROP TABLE live_sync_connections;
         ALTER TABLE push_deliveries DROP COLUMN not_before_ms;
         ALTER TABLE notification_intents DROP COLUMN event_seq;
         DELETE FROM schema_migrations WHERE version=11;
         ALTER TABLE push_registrations ADD COLUMN last_apns_reason TEXT;
         INSERT INTO schema_migrations VALUES (10);",
    )
    .unwrap();
    let service = Service::open(
        dir.path().into(),
        "https://inbox.example".into(),
        true,
        Webhooks::PublicOnly,
    )
    .await
    .unwrap();
    let owner = Client {
        router: service.router(),
        token,
    };
    let rid = owner.create().await;
    assert_eq!(owner.wait("mac", 0, 0, 0).await[0]["requestId"], rid);
    assert_eq!(
        conn.query_row(
            "SELECT count(*) FROM schema_migrations WHERE version IN (10,11)",
            [],
            |row| row.get::<_, i64>(0)
        )
        .unwrap(),
        2
    );
}
