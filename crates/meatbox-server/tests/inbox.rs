mod support;
use axum::body::{Body, Bytes};
use meatbox_server::Service;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::sync::Arc;
use support::*;
use tokio::sync::Barrier;

impl Inbox {
    async fn sql(&self, sql: &'static str) {
        let path = self.dir.path().join("meatbox.sqlite3");
        tokio::task::spawn_blocking(move || {
            rusqlite::Connection::open(path)
                .unwrap()
                .execute_batch(sql)
                .unwrap();
        })
        .await
        .unwrap()
    }

    async fn credential(&self, kind: &str) -> (Client, String) {
        let row = self
            .owner
            .call(
                "POST",
                "/credentials",
                json!({"credentialKind":kind,
            "allowAllProjects":true,"label":"device","allowedOperations":["*"]}),
                201,
            )
            .await;
        (
            Client {
                router: self.service.router(),
                token: row["token"].as_str().unwrap().into(),
            },
            row["credentialId"].as_str().unwrap().into(),
        )
    }
}

#[tear_pbt::test]
fn command_sequence(commands: Vec<u8>) {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async {
            let inbox = Inbox::open().await;
            let caller = &inbox.owner;
            let rid = caller.create().await;
            let mut state = "open";
            let mut question = Value::Null;
            let mut events = 0;
            for command in commands {
                let (action, body, expected, next) = match (command % 4, state) {
                    (0, "open") => (
                        "clarifications".into(),
                        json!({"baseRevision":1,"text":"Which?"}),
                        200,
                        "waitingForReply",
                    ),
                    (1, "waitingForReply") => (
                        format!("clarifications/{}/reply", question.as_str().unwrap()),
                        json!({"text":"Any"}),
                        200,
                        "open",
                    ),
                    (2, "open") => ("answer".into(), submission(&rid), 200, "answered"),
                    (3, "open" | "waitingForReply") => (
                        "cancel".into(),
                        json!({"reason":"finished","baseRevision":1}),
                        200,
                        "cancelled",
                    ),
                    (_, "answered") => ("answer".into(), submission(&rid), 200, "answered"),
                    (_, "cancelled") => (
                        "cancel".into(),
                        json!({"reason":"finished","baseRevision":1}),
                        409,
                        "cancelled",
                    ),
                    _ => (
                        "clarifications".into(),
                        json!({"baseRevision":2,"text":"Which?"}),
                        409,
                        state,
                    ),
                };
                let result = caller
                    .call("POST", &format!("/requests/{rid}/{action}"), body, expected)
                    .await;
                if next == "waitingForReply" && next != state {
                    question = result["event"]["eventId"].clone();
                    events += 1;
                }
                if next == "answered" {
                    assert_eq!(result["replay"], state == "answered");
                    if next != state {
                        events += 1
                    }
                }
                state = next;
                let snapshot = caller.call("GET", "/sync/snapshot", Value::Null, 200).await;
                assert_eq!(snapshot["requests"][0]["revision"]["state"], state);
                assert_eq!(snapshot["deliveryStates"].as_array().unwrap().len(), events);
                if state == "cancelled" {
                    assert!(snapshot["deliveryStates"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .all(|e| e["delivery"] == "retired"));
                }
            }
        });
}

#[tokio::test(flavor = "multi_thread")]
async fn answer_race_single_winner() {
    for count in 2..=8 {
        let inbox = Inbox::open().await;
        let rid = inbox.owner.create().await;
        let barrier = Arc::new(Barrier::new(count));
        let mut tasks = tokio::task::JoinSet::new();
        for index in 0..count {
            let (device, _) = inbox.credential("owner_device").await;
            let barrier = barrier.clone();
            let rid = rid.clone();
            tasks.spawn(async move {
                let mut answer = submission(&rid);
                answer["answer"]["text"] = json!(index.to_string());
                barrier.wait().await;
                device
                    .raw(
                        "POST",
                        &format!("/requests/{rid}/answer"),
                        Body::from(answer.to_string()),
                    )
                    .await
            });
        }
        let mut winners = 0;
        let mut outcomes = vec![];
        while let Some(result) = tasks.join_next().await {
            let (status, data) = result.unwrap();
            match status {
                200 => {
                    winners += 1;
                    outcomes.push(data["outcome"].clone());
                }
                409 => {
                    assert_eq!(data["code"], "already_answered");
                    outcomes.push(data["winningOutcome"].clone());
                }
                _ => panic!("{status} {data}"),
            }
        }
        assert_eq!(winners, 1);
        assert!(outcomes.iter().all(|o| o == &outcomes[0]));
    }
}

#[tokio::test]
async fn fast_answer_idempotent_replay() {
    let inbox = Inbox::open().await;
    let client = &inbox.owner;
    let rid = client.create().await;
    client
        .call(
            "POST",
            &format!("/requests/{rid}/answer"),
            submission(&rid),
            200,
        )
        .await;
    let replay = client.call("POST", "/requests", command(), 200).await;
    assert_eq!(replay["requestId"], rid);
    assert_eq!(replay["replayed"], true);
    let mut changed = command();
    changed["presentation"]["question"] = json!("Another color?");
    let conflict = client.call("POST", "/requests", changed.clone(), 409).await;
    assert_eq!(conflict["code"], "idempotency_key_conflict");
    changed["idempotencyKey"] = json!("new");
    assert_ne!(
        client.call("POST", "/requests", changed, 200).await["requestId"],
        rid
    );
}

#[tokio::test]
async fn cursor_compaction_and_snapshot_recovery() {
    let inbox = Inbox::open().await;
    let rid = inbox.owner.create().await;
    inbox
        .sql(
            "UPDATE accounts SET compacted_before_seq=(SELECT max(seq) FROM cursor_log);
        DELETE FROM cursor_log;",
        )
        .await;
    for cursor in [0, u64::MAX] {
        let error = inbox
            .owner
            .call("GET", &format!("/sync?cursor={cursor}"), Value::Null, 410)
            .await;
        assert_eq!(error["code"], "cursor_expired");
    }
    let snapshot = inbox
        .owner
        .call("GET", "/sync/snapshot", Value::Null, 200)
        .await;
    assert_eq!(snapshot["requests"][0]["identity"]["requestId"], rid);
    inbox
        .owner
        .call(
            "POST",
            &format!("/requests/{rid}/answer"),
            submission(&rid),
            200,
        )
        .await;
    let delta = inbox
        .owner
        .call(
            "GET",
            &format!("/sync?cursor={}", snapshot["cursor"]),
            Value::Null,
            200,
        )
        .await;
    assert!(delta["changes"]
        .as_array()
        .unwrap()
        .iter()
        .any(|d| d["deliveryStates"][0]["delivery"] == "saved"));
}

fn digest() -> String {
    format!("sha256:{}", hex::encode(Sha256::digest(b"abc")))
}
async fn init(client: &Client) -> Value {
    client
        .call(
            "POST",
            "/uploads/init",
            json!({"project":"demo","operationKind":"publish",
        "files":[{"digest":digest(),"byteSize":3,"mediaType":"text/plain"}]}),
            200,
        )
        .await["uploads"][0]
        .clone()
}

#[tokio::test]
async fn interrupted_upload_and_gc_safety() {
    let inbox = Inbox::open().await;
    let client = &inbox.owner;
    let upload = init(client).await;
    let path = format!("/uploads/{}", upload["uploadId"].as_str().unwrap());
    for (bytes, expected) in [("ab", 422), ("xyz", 422), ("abcd", 413), ("abc", 204)] {
        assert_eq!(
            client.raw("PUT", &path, Body::from(bytes)).await.0,
            expected
        );
    }
    let pin = init(client).await;
    assert_eq!(pin["status"], "alreadyPresent");
    client.call("DELETE", &path, Value::Null, 204).await;
    let blob = format!("/blobs/{}", &digest()[7..]);
    let (gc, read) = tokio::join!(
        inbox.service.gc_expired_uploads(),
        client.call("GET", &blob, Value::Null, 200)
    );
    gc.unwrap();
    assert_eq!(read, "abc");
    let mut input = command();
    input["evidence"]["attachments"] = json!([{"id":"item","mediaType":"text/plain",
        "accessibleDescription":"text","blindSafe":true,
        "availability":{"kind":"present","byteSize":3,"digest":digest()}}]);
    client.call("POST", "/requests", input, 200).await;
    inbox.sql("UPDATE staged_uploads SET expires_at=0").await;
    inbox.service.gc_expired_uploads().await.unwrap();
    assert_eq!(client.call("GET", &blob, Value::Null, 200).await, "abc");
}

#[tokio::test]
async fn revocation_during_upload_and_publish() {
    let inbox = Inbox::open().await;
    let (client, credential) = inbox.credential("publisher").await;
    let upload = init(&client).await;
    let path = format!("/uploads/{}", upload["uploadId"].as_str().unwrap());
    let ready = Arc::new(Barrier::new(3));
    let release = Arc::new(Barrier::new(3));
    let mut tasks = tokio::task::JoinSet::new();
    for (method, target, data) in [
        ("PUT", path, Bytes::from_static(b"abc")),
        (
            "POST",
            "/requests".into(),
            Bytes::from(command().to_string()),
        ),
    ] {
        let ready = ready.clone();
        let release = release.clone();
        let writer = client.clone();
        let body = Body::from_stream(futures_util::stream::once(async move {
            ready.wait().await;
            release.wait().await;
            Ok::<_, std::io::Error>(data)
        }));
        tasks.spawn(async move { writer.raw(method, &target, body).await });
    }
    ready.wait().await;
    inbox
        .owner
        .call(
            "POST",
            &format!("/credentials/{credential}/revoke"),
            json!({}),
            200,
        )
        .await;
    release.wait().await;
    while let Some(task) = tasks.join_next().await {
        assert_eq!(task.unwrap().0, 401);
    }
    assert_eq!(
        inbox.owner.call("GET", "/requests", Value::Null, 200).await["requests"],
        json!([])
    );
}

#[tokio::test]
async fn draft_conflict_privacy_and_search() {
    let inbox = Inbox::open().await;
    let (publisher, _) = inbox.credential("publisher").await;
    let rid = publisher.create().await;
    let path = format!("/requests/{rid}/drafts");
    let draft = |note: &str| {
        json!({"baseRevision":1,"expectedVersion":0,
        "draft":{"extension":{"note":note}}})
    };
    inbox
        .owner
        .call("PUT", &path, draft("privateword"), 200)
        .await;
    let conflict = inbox.owner.call("PUT", &path, draft("branch"), 409).await;
    let all = inbox
        .owner
        .call("GET", &format!("{path}?baseRevision=1"), Value::Null, 200)
        .await;
    assert_eq!(
        all["conflictBranches"][0]["branchId"],
        conflict["savedConflictBranchId"]
    );
    assert_eq!(
        all["conflictBranches"][0]["draft"],
        draft("branch")["draft"]
    );
    assert_eq!(all["draft"], draft("privateword")["draft"]);
    publisher
        .call("GET", &format!("{path}?baseRevision=1"), Value::Null, 403)
        .await;
    assert!(!publisher
        .call("GET", &format!("/requests/{rid}"), Value::Null, 200)
        .await
        .to_string()
        .contains("privateword"));
    for q in ["privateword", "%22%20OR%20%2A%20%28", "NEAR%28foo", "%00"] {
        assert_eq!(
            publisher
                .call("GET", &format!("/search?q={q}"), Value::Null, 200)
                .await["requests"],
            json!([])
        );
    }
    assert_eq!(
        publisher
            .call("GET", "/search?q=Palette", Value::Null, 200)
            .await["requests"][0]["requestId"],
        rid
    );
}

#[tokio::test]
async fn webhook_destination_policy() {
    let inbox = Inbox::open().await;
    for url in [
        "http://169.254.169.254/",
        "http://[::ffff:169.254.169.254]/",
        "file:///tmp/a",
    ] {
        let error = inbox
            .owner
            .call(
                "PUT",
                "/conversations/demo/route",
                json!({"transport":"webhook","webhookUrl":url}),
                400,
            )
            .await;
        assert_eq!(error["code"], "invalid_webhook_url");
    }
}
