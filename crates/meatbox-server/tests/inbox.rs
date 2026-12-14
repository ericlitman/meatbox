mod support;
use axum::body::{Body, Bytes};
use futures_util::StreamExt;
use meatbox_server::{Service, Webhooks};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    path::Path,
    sync::Arc,
    time::{Duration, Instant},
};
use support::*;
use tokio::sync::Barrier;

async fn execute(dir: &Path, sql: String) {
    let path = dir.join("meatbox.sqlite3");
    tokio::task::spawn_blocking(move || {
        rusqlite::Connection::open(path)
            .unwrap()
            .execute_batch(&sql)
            .unwrap();
    })
    .await
    .unwrap()
}

async fn number(dir: &Path, sql: &'static str) -> i64 {
    let path = dir.join("meatbox.sqlite3");
    tokio::task::spawn_blocking(move || {
        rusqlite::Connection::open(path)
            .unwrap()
            .query_row(sql, [], |r| r.get(0))
            .unwrap()
    })
    .await
    .unwrap()
}

impl Inbox {
    async fn sql(&self, sql: &str) {
        execute(self.dir.path(), sql.into()).await
    }

    async fn credential(&self, kind: &str) -> (Client, String) {
        self.granted(kind, json!(["*"])).await
    }

    async fn granted(&self, kind: &str, operations: Value) -> (Client, String) {
        let row = self
            .owner
            .call(
                "POST",
                "/credentials",
                json!({"credentialKind":kind,
            "allowAllProjects":true,"label":"device","allowedOperations":operations}),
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
                        json!({"requestId":rid,"reason":"finished","baseRevision":1}),
                        200,
                        "cancelled",
                    ),
                    (_, "answered") => ("answer".into(), submission(&rid), 200, "answered"),
                    (_, "cancelled") => (
                        "cancel".into(),
                        json!({"requestId":rid,"reason":"finished","baseRevision":1}),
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
        .any(|d| d["deliveryState"]["delivery"] == "saved"));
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

async fn account_id(client: &Client) -> String {
    client.call("GET", "/session", Value::Null, 200).await["accountId"]
        .as_str()
        .unwrap()
        .into()
}

fn draft_doc(account: &str, rid: &str, note: &str) -> Value {
    json!({"accountId":account,"requestId":rid,"baseRevision":1,"items":[],
        "generalNote":note,"scopeExtensions":[],"updatedAt":"2026-01-01T00:00:00Z"})
}

fn draft_put(expected: u64, draft: Value) -> Value {
    json!({"baseRevision":1,"expectedVersion":expected,"draft":draft})
}

#[tokio::test]
async fn draft_conflict_privacy_and_search() {
    let inbox = Inbox::open().await;
    let (publisher, _) = inbox.credential("publisher").await;
    let account = account_id(&inbox.owner).await;
    let rid = publisher.create().await;
    let path = format!("/requests/{rid}/drafts");
    let private = draft_doc(&account, &rid, "privateword");
    let branch = draft_doc(&account, &rid, "branch");
    inbox
        .owner
        .call("PUT", &path, draft_put(0, private.clone()), 200)
        .await;
    let conflict = inbox
        .owner
        .call("PUT", &path, draft_put(0, branch.clone()), 409)
        .await;
    let all = inbox
        .owner
        .call("GET", &format!("{path}?baseRevision=1"), Value::Null, 200)
        .await;
    let branches = json!([{"branchId":conflict["savedConflictBranchId"],"draft":branch}]);
    assert_eq!(
        all,
        json!({"draftVersion":1,"draft":private,"conflictBranches":branches})
    );
    assert_eq!(
        conflict,
        json!({"code":"draft_conflict","currentVersion":1,"currentDraft":private,
            "savedConflictBranchId":conflict["savedConflictBranchId"],
            "conflictBranches":branches})
    );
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
async fn draft_versions_survive_delete_and_reject_malformed_drafts() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let account = account_id(owner).await;
    let rid = owner.create().await;
    let path = format!("/requests/{rid}/drafts");
    let read = format!("{path}?baseRevision=1");
    owner.call("GET", &read, Value::Null, 404).await;
    let first = owner
        .call(
            "PUT",
            &path,
            draft_put(0, draft_doc(&account, &rid, "one")),
            200,
        )
        .await;
    assert_eq!(first["draftVersion"], 1);
    owner
        .call(
            "DELETE",
            &format!("{path}?baseRevision=1&branchId=main"),
            Value::Null,
            204,
        )
        .await;
    assert_eq!(
        owner.call("GET", &read, Value::Null, 404).await["code"],
        "not_found"
    );
    let recreated = draft_doc(&account, &rid, "two");
    let second = owner
        .call("PUT", &path, draft_put(0, recreated.clone()), 200)
        .await;
    assert_eq!(second["draftVersion"], 3);
    let stale = owner
        .call(
            "PUT",
            &path,
            draft_put(1, draft_doc(&account, &rid, "stale")),
            409,
        )
        .await;
    assert_eq!(stale["currentVersion"], 3);
    assert_eq!(stale["currentDraft"], recreated);
    assert_eq!(
        owner.call("GET", &read, Value::Null, 200).await["draft"],
        recreated
    );

    let mut unknown = draft_doc(&account, &rid, "x");
    unknown["generalNotes"] = json!("typo");
    let mut missing = draft_doc(&account, &rid, "x");
    missing.as_object_mut().unwrap().remove("updatedAt");
    let mut foreign = draft_doc(&account, &rid, "x");
    foreign["requestId"] = json!("req_other");
    for (body, status) in [
        (draft_put(3, unknown), 422),
        (draft_put(3, missing), 422),
        (draft_put(3, json!({"extension":{"note":"x"}})), 422),
        (
            json!({"baseRevision":1,"expectedVersion":3,"draft":draft_doc(&account, &rid, "x"),
            "extra":true}),
            422,
        ),
        (draft_put(3, foreign), 400),
    ] {
        owner.call("PUT", &path, body, status).await;
    }
    assert_eq!(
        owner.call("GET", &read, Value::Null, 200).await["draftVersion"],
        3
    );
}

fn keys(value: &Value) -> Vec<&str> {
    let mut keys: Vec<&str> = value
        .as_object()
        .unwrap()
        .keys()
        .map(String::as_str)
        .collect();
    keys.sort_unstable();
    keys
}

fn same_shape(live: &Value, fixture: &Value) -> bool {
    match (live, fixture) {
        (Value::Object(a), Value::Object(b)) => {
            a.len() == b.len()
                && a.iter()
                    .all(|(k, v)| b.get(k).is_some_and(|w| same_shape(v, w)))
        }
        (Value::Array(a), Value::Array(b)) => a.iter().all(|v| b.iter().any(|w| same_shape(v, w))),
        (a, b) => std::mem::discriminant(a) == std::mem::discriminant(b),
    }
}

#[tokio::test]
async fn swift_wire_shapes() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let account = account_id(owner).await;
    let initial = owner.call("GET", "/sync/snapshot", Value::Null, 200).await;
    let rid = owner.create().await;
    let ask = json!({"requestId":rid,"baseRevision":1,"text":"Which shade?"});
    let (status, ask_receipt) = owner
        .send(
            "POST",
            &format!("/requests/{rid}/clarifications"),
            Body::from(ask.to_string()),
            &[("idempotency-key", "ask-1")],
        )
        .await;
    assert_eq!(status, 200, "{ask_receipt}");
    let question = ask_receipt["event"]["eventId"].as_str().unwrap();
    owner
        .call(
            "POST",
            &format!("/requests/{rid}/clarifications/{question}/reply"),
            json!({"text":"Any warm one"}),
            200,
        )
        .await;
    let path = format!("/requests/{rid}/drafts");
    let draft = owner
        .call(
            "PUT",
            &path,
            draft_put(0, draft_doc(&account, &rid, "main")),
            200,
        )
        .await;
    let conflict = owner
        .call(
            "PUT",
            &path,
            draft_put(0, draft_doc(&account, &rid, "copy")),
            409,
        )
        .await;
    owner
        .call("GET", &format!("{path}?baseRevision=2"), Value::Null, 404)
        .await;
    let answer_receipt = owner
        .call(
            "POST",
            &format!("/requests/{rid}/answer"),
            submission(&rid),
            200,
        )
        .await;
    let event = &answer_receipt["event"];
    let acknowledgement = json!({"eventId":event["eventId"],
        "ownerConsumerId":event["ownerConsumerId"],"conversationId":event["conversationId"]});
    owner
        .call(
            "POST",
            &format!("/events/{}/ack", event["eventId"].as_str().unwrap()),
            acknowledgement.clone(),
            200,
        )
        .await;

    let mut second = command();
    second["idempotencyKey"] = json!("second");
    let other = owner.call("POST", "/requests", second, 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    let mut replacement = owner
        .call("GET", &format!("/requests/{other}"), Value::Null, 200)
        .await["request"]
        .clone();
    replacement["revision"]["revision"] = json!(2);
    replacement["revision"]["changeSummary"] = json!("Reworded the question");
    replacement["presentation"]["question"] = json!("Choose a warmer color");
    let revision_update = json!({"requestId":other,"baseRevision":1,"replacement":replacement});
    let revised = owner
        .call(
            "POST",
            &format!("/requests/{other}/revisions"),
            revision_update.clone(),
            200,
        )
        .await;
    assert_eq!(revised["revision"], 2);
    let cancellation = json!({"requestId":other,"baseRevision":2,"reason":"No longer needed"});
    owner
        .call(
            "POST",
            &format!("/requests/{other}/cancel"),
            cancellation.clone(),
            200,
        )
        .await;

    let snapshot = owner.call("GET", "/sync/snapshot", Value::Null, 200).await;
    let page = owner
        .call(
            "GET",
            &format!("/sync?cursor={}", initial["cursor"]),
            Value::Null,
            200,
        )
        .await;

    assert_eq!(
        keys(&snapshot),
        [
            "configVersion",
            "cursor",
            "deliveryStates",
            "drafts",
            "projects",
            "requests"
        ]
    );
    for delivery in snapshot["deliveryStates"].as_array().unwrap() {
        assert_eq!(keys(delivery), ["delivery", "eventId"]);
    }
    assert_eq!(snapshot["drafts"].as_array().unwrap().len(), 1);
    for remote in snapshot["drafts"]
        .as_array()
        .unwrap()
        .iter()
        .chain([&draft])
    {
        assert_eq!(keys(remote), ["conflictBranches", "draft", "draftVersion"]);
        serde_json::from_value::<meatbox_core::DraftDocument>(remote["draft"].clone()).unwrap();
        for branch in remote["conflictBranches"].as_array().unwrap() {
            assert_eq!(keys(branch), ["branchId", "draft"]);
        }
    }
    assert_eq!(
        snapshot["drafts"][0]["conflictBranches"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(
        keys(&conflict),
        [
            "code",
            "conflictBranches",
            "currentDraft",
            "currentVersion",
            "savedConflictBranchId"
        ]
    );
    serde_json::from_value::<meatbox_core::DraftDocument>(conflict["currentDraft"].clone())
        .unwrap();
    for request in snapshot["requests"].as_array().unwrap() {
        serde_json::from_value::<meatbox_core::DecisionRequest>(request.clone()).unwrap();
    }
    assert_eq!(
        keys(&page),
        ["changes", "configVersion", "cursor", "hasMore"]
    );
    let mut kinds = std::collections::BTreeSet::new();
    for change in page["changes"].as_array().unwrap() {
        let fields = keys(change);
        assert_eq!(fields.len(), 2, "{change}");
        assert!(fields.contains(&"seq"));
        let kind = *fields.iter().find(|k| **k != "seq").unwrap();
        match kind {
            "request" => {
                serde_json::from_value::<meatbox_core::DecisionRequest>(change[kind].clone())
                    .unwrap();
            }
            "deliveryState" => assert_eq!(keys(&change[kind]), ["delivery", "eventId"]),
            "draft" => assert_eq!(
                keys(&change[kind]),
                ["conflictBranches", "draft", "draftVersion"]
            ),
            _ => panic!("{change}"),
        }
        kinds.insert(kind);
    }
    assert_eq!(kinds.len(), 3);
    for receipt in [&ask_receipt, &answer_receipt] {
        assert!(receipt["currentRevision"].is_u64(), "{receipt}");
        serde_json::from_value::<meatbox_core::EventEnvelope>(receipt["event"].clone()).unwrap();
    }
    assert_eq!(
        keys(&ask_receipt),
        ["currentRevision", "event", "replay", "status"]
    );
    assert_eq!(ask_receipt["currentRevision"], 1);
    assert_eq!(
        ask_receipt["event"]["payload"]["kind"],
        "clarificationQuestion"
    );

    let wire = json!({"initialSnapshot":initial,"snapshot":snapshot,"page":page,
        "draft":draft,"draftConflict":conflict,"answerReceipt":answer_receipt,
        "askReceipt":ask_receipt,"revisionUpdate":revision_update,
        "cancellation":cancellation,"acknowledgement":acknowledgement});
    let fixture: Value = serde_json::from_str(include_str!(
        "../../../fixtures/synthetic/wire/v1/sync.json"
    ))
    .unwrap();
    assert!(same_shape(&wire, &fixture), "{wire}");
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

#[tokio::test]
async fn ask_back_replays_idempotency_key() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let rid = owner.create().await;
    let path = format!("/requests/{rid}/clarifications");
    let ask =
        |text: &str| Body::from(json!({"requestId":rid,"baseRevision":1,"text":text}).to_string());
    let key = [("idempotency-key", "ask-key")];
    let (status, first) = owner.send("POST", &path, ask("Which?"), &key).await;
    assert_eq!(status, 200, "{first}");
    assert_eq!(first["replay"], false);
    let (status, retry) = owner.send("POST", &path, ask("Which?"), &key).await;
    assert_eq!(status, 200, "{retry}");
    assert_eq!(retry["replay"], true);
    assert_eq!(retry["event"], first["event"]);
    assert_eq!(retry["currentRevision"], first["currentRevision"]);
    let (status, changed) = owner.send("POST", &path, ask("Other?"), &key).await;
    assert_eq!(
        (status, changed["code"].as_str()),
        (409, Some("idempotency_key_conflict"))
    );
    let wrong = json!({"requestId":"req_other","baseRevision":1,"text":"Which?"});
    owner.call("POST", &path, wrong, 400).await;
    let snapshot = owner.call("GET", "/sync/snapshot", Value::Null, 200).await;
    assert_eq!(snapshot["deliveryStates"].as_array().unwrap().len(), 1);
}

#[tokio::test]
async fn strict_revision_cancel_and_ack_commands() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let rid = owner.create().await;
    let request = owner
        .call("GET", &format!("/requests/{rid}"), Value::Null, 200)
        .await["request"]
        .clone();
    let mut replacement = request.clone();
    replacement["revision"]["revision"] = json!(2);
    replacement["revision"]["changeSummary"] = json!("Reworded the question");
    replacement["presentation"]["question"] = json!("Choose a cooler color");
    let revise = format!("/requests/{rid}/revisions");
    for (body, status) in [
        (
            json!({"requestId":rid,"baseRevison":1,"replacement":replacement}),
            422,
        ),
        (
            json!({"requestId":rid,"baseRevision":1,"replacement":replacement,"extra":1}),
            422,
        ),
        (
            json!({"requestId":"req_other","baseRevision":1,"replacement":replacement}),
            400,
        ),
        (json!({"requestId":rid,"baseRevision":1}), 422),
    ] {
        owner.call("POST", &revise, body, status).await;
    }
    assert_eq!(
        owner
            .call("GET", &format!("/requests/{rid}"), Value::Null, 200)
            .await["request"],
        request
    );
    let revised = owner
        .call(
            "POST",
            &revise,
            json!({"requestId":rid,"baseRevision":1,"replacement":replacement}),
            200,
        )
        .await;
    assert_eq!(
        revised["request"]["presentation"]["question"],
        "Choose a cooler color"
    );
    assert_eq!(revised["request"]["presentation"]["projectDisplay"], "demo");

    let cancel = format!("/requests/{rid}/cancel");
    for (body, status) in [
        (json!({"baseRevision":2,"reason":"done"}), 422),
        (
            json!({"requestId":rid,"baseRevision":2,"reason":"done","handledElsewere":true}),
            422,
        ),
        (
            json!({"requestId":"req_other","baseRevision":2,"reason":"done"}),
            400,
        ),
    ] {
        owner.call("POST", &cancel, body, status).await;
    }
    let cancelled = owner
        .call(
            "POST",
            &cancel,
            json!({"requestId":rid,"baseRevision":2,"reason":"done","handledElsewhere":true}),
            200,
        )
        .await;
    assert_eq!(
        cancelled["request"]["revision"]["state"],
        "handledElsewhere"
    );

    let answered = owner.create_with("ack").await;
    let receipt = owner
        .call(
            "POST",
            &format!("/requests/{answered}/answer"),
            submission(&answered),
            200,
        )
        .await;
    let event = &receipt["event"];
    let ack = format!("/events/{}/ack", event["eventId"].as_str().unwrap());
    let good = json!({"eventId":event["eventId"],"ownerConsumerId":event["ownerConsumerId"],
        "conversationId":event["conversationId"]});
    let mut extra = good.clone();
    extra["leaseId"] = json!("x");
    let mut misspelled = good.clone();
    misspelled.as_object_mut().unwrap().remove("conversationId");
    misspelled["conversationID"] = event["conversationId"].clone();
    let mut foreign = good.clone();
    foreign["conversationId"] = json!("elsewhere");
    for (body, status) in [
        (json!({}), 422),
        (extra, 422),
        (misspelled, 422),
        (foreign, 403),
    ] {
        owner.call("POST", &ack, body, status).await;
    }
    assert_eq!(
        owner.call("POST", &ack, good, 200).await["delivery"],
        "acknowledged"
    );
}

#[tokio::test]
async fn create_and_publish_replay_before_routing_and_state() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let created = owner.call("POST", "/requests", command(), 200).await;
    let project = created["projectId"].as_str().unwrap();
    owner
        .call(
            "PATCH",
            &format!("/projects/{project}"),
            json!({"slug":"renamed"}),
            200,
        )
        .await;
    let replay = owner.call("POST", "/requests", command(), 200).await;
    assert_eq!(replay["replayed"], true);
    assert_eq!(replay["requestId"], created["requestId"]);

    let mut staged = command();
    staged["project"] = json!("renamed");
    staged["mode"] = json!("staged");
    staged["idempotencyKey"] = json!("staged");
    let rid = owner.call("POST", "/requests", staged, 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    let publish = format!("/requests/{rid}/publish");
    let published = owner
        .call("POST", &publish, json!({"revision":1}), 200)
        .await;
    assert_eq!(published["published"], true);
    owner
        .call(
            "POST",
            &format!("/requests/{rid}/answer"),
            submission(&rid),
            200,
        )
        .await;
    let retry = owner
        .call("POST", &publish, json!({"revision":1}), 200)
        .await;
    assert_eq!(retry["replayed"], true);
    assert_eq!(retry["state"], "open");
    let changed = owner
        .call("POST", &publish, json!({"revision":2}), 409)
        .await;
    assert_eq!(changed["code"], "idempotency_key_conflict");
}

#[tokio::test]
async fn reply_rejects_expired_request() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let rid = owner.create().await;
    let event = owner
        .call(
            "POST",
            &format!("/requests/{rid}/clarifications"),
            json!({"baseRevision":1,"text":"Which?"}),
            200,
        )
        .await["event"]["eventId"]
        .as_str()
        .unwrap()
        .to_owned();
    inbox
        .sql(
            "UPDATE request_revisions SET request_json=json_set(request_json,
            '$.revision.expiresAt','2000-01-01T00:00:00Z')",
        )
        .await;
    let error = owner
        .call(
            "POST",
            &format!("/requests/{rid}/clarifications/{event}/reply"),
            json!({"text":"Any"}),
            409,
        )
        .await;
    assert_eq!(error["code"], "expired");
    let detail = owner
        .call("GET", &format!("/requests/{rid}"), Value::Null, 200)
        .await;
    assert_eq!(detail["request"]["revision"]["state"], "waitingForReply");
}

#[tokio::test]
async fn publish_grant_and_route_handoff() {
    let inbox = Inbox::open().await;
    let (publish_only, _) = inbox.granted("publisher", json!(["publish"])).await;
    publish_only
        .call(
            "PUT",
            "/conversations/guarded/route",
            json!({"transport":"pollOnly"}),
            403,
        )
        .await;
    publish_only.create().await;

    let (original, _) = inbox.credential("publisher").await;
    let (successor, successor_id) = inbox.credential("publisher").await;
    let mut staged = command();
    staged["mode"] = json!("staged");
    staged["conversationId"] = json!("handed");
    let rid = original
        .call("POST", "/requests", staged.clone(), 200)
        .await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    staged["idempotencyKey"] = json!("rerouted");
    let rerouted = original.call("POST", "/requests", staged, 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    original
        .call(
            "PUT",
            "/conversations/handed/route",
            json!({"ownerConsumerId":successor_id,"handoff":true}),
            200,
        )
        .await;
    let published = original
        .call(
            "POST",
            &format!("/requests/{rid}/publish"),
            json!({"revision":1}),
            200,
        )
        .await;
    assert_eq!(
        published["request"]["returnRoute"]["ownerConsumerId"],
        successor_id
    );
    original
        .call(
            "POST",
            &format!("/requests/{rerouted}/publish"),
            json!({"revision":1,"returnRoute":{"transport":"pollOnly"}}),
            403,
        )
        .await;
    successor
        .call(
            "POST",
            &format!("/requests/{rerouted}/publish"),
            json!({"revision":1}),
            403,
        )
        .await;
}

#[tokio::test]
async fn search_covers_outcomes_every_term_and_time_order() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let mut ids = vec![];
    for index in 0..12 {
        ids.push(owner.create_with(&format!("order-{index}")).await);
    }
    let listed: Vec<Value> = owner.call("GET", "/requests", Value::Null, 200).await["requests"]
        .as_array()
        .unwrap()
        .iter()
        .map(|r| r["requestId"].clone())
        .collect();
    ids.reverse();
    assert_eq!(listed, ids.iter().map(|id| json!(id)).collect::<Vec<_>>());

    let rid = owner.create().await;
    let question = owner
        .call(
            "POST",
            &format!("/requests/{rid}/clarifications"),
            json!({"baseRevision":1,"text":"Which undertone?"}),
            200,
        )
        .await["event"]["eventId"]
        .as_str()
        .unwrap()
        .to_owned();
    let search = |q: String| async move {
        owner
            .call("GET", &format!("/search?q={q}"), Value::Null, 200)
            .await["requests"]
            .as_array()
            .unwrap()
            .iter()
            .map(|r| r["requestId"].clone())
            .collect::<Vec<_>>()
    };
    assert_eq!(search("undertone".into()).await, [json!(rid)]);
    let mut answered = submission(&rid);
    answered["answer"]["text"] = json!("vermilion please");
    owner
        .call(
            "POST",
            &format!("/requests/{rid}/clarifications/{question}/reply"),
            json!({"text":"warm"}),
            200,
        )
        .await;
    owner
        .call("POST", &format!("/requests/{rid}/answer"), answered, 200)
        .await;
    assert_eq!(search("vermilion".into()).await, [json!(rid)]);
    assert_eq!(search("warm".into()).await, [json!(rid)]);
    let many = format!("{}%20nomatchword", vec!["Palette"; 40].join("%20"));
    assert_eq!(search(many).await, Vec::<Value>::new());
    let padded = format!("Palette{}nomatchword", "%20".repeat(1100));
    assert_eq!(search(padded).await, Vec::<Value>::new());
}

#[tokio::test]
async fn unattached_blobs_stay_private_to_their_uploader() {
    let inbox = Inbox::open().await;
    let (uploader, _) = inbox.credential("publisher").await;
    let (other, _) = inbox.credential("publisher").await;
    let upload = init(&uploader).await;
    let path = format!("/uploads/{}", upload["uploadId"].as_str().unwrap());
    assert_eq!(uploader.raw("PUT", &path, Body::from("abc")).await.0, 204);
    let blob = format!("/blobs/{}", &digest()[7..]);
    other.call("GET", &blob, Value::Null, 404).await;
    assert_eq!(init(&other).await["status"], "uploadRequired");
    assert_eq!(uploader.call("GET", &blob, Value::Null, 200).await, "abc");
    assert_eq!(init(&uploader).await["status"], "alreadyPresent");
}

#[tokio::test(flavor = "multi_thread")]
async fn upload_parts_recover_after_drop_and_restart() {
    let inbox = Inbox::open().await;
    let upload = init(&inbox.owner).await;
    let uid = upload["uploadId"].as_str().unwrap().to_owned();
    let part = inbox.dir.path().join(format!("blobs/.tmp/{uid}.part"));
    let path = format!("/uploads/{uid}");
    let writer = inbox.owner.clone();
    let target = path.clone();
    let task = tokio::spawn(async move {
        let first = futures_util::stream::iter([Ok(Bytes::from_static(b"a"))]);
        let stalled = futures_util::stream::pending::<Result<Bytes, std::io::Error>>();
        let body = Body::from_stream(first.chain(stalled));
        writer.raw("PUT", &target, body).await
    });
    let start = Instant::now();
    while !part.exists() {
        assert!(start.elapsed() < Duration::from_secs(5));
        tokio::task::yield_now().await;
    }
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
    assert!(!part.exists());
    assert_eq!(
        inbox.owner.raw("PUT", &path, Body::from("abc")).await.0,
        204
    );

    let orphan = inbox.dir.path().join("blobs/.tmp/upl_orphan.part");
    std::fs::write(&orphan, b"partial").unwrap();
    let Inbox {
        service,
        owner,
        dir,
    } = inbox;
    drop((service, owner));
    Service::open(
        dir.path().into(),
        "https://inbox.example".into(),
        false,
        Webhooks::PublicOnly,
    )
    .await
    .unwrap();
    assert!(!orphan.exists());
}

#[tokio::test(flavor = "multi_thread")]
async fn event_leases_are_token_bound_and_wake_on_expiry() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let rid = owner.create().await;
    owner
        .call(
            "POST",
            &format!("/requests/{rid}/answer"),
            submission(&rid),
            200,
        )
        .await;
    let first = owner
        .call("POST", "/events/pull", json!({"leaseSeconds":30}), 200)
        .await["events"][0]
        .clone();
    let eid = first["eventId"].as_str().unwrap().to_owned();
    let stale = first["leaseId"].as_str().unwrap().to_owned();
    for action in ["renew", "nack"] {
        owner
            .call(
                "POST",
                &format!("/events/{eid}/{action}"),
                json!({"leaseId":"lease_wrong"}),
                409,
            )
            .await;
    }
    inbox.sql("UPDATE delivery_events SET lease_until=0").await;
    let second = owner
        .call("POST", "/events/pull", json!({"leaseSeconds":30}), 200)
        .await["events"][0]
        .clone();
    let current = second["leaseId"].as_str().unwrap();
    assert_ne!(current, stale);
    for action in ["renew", "nack"] {
        owner
            .call(
                "POST",
                &format!("/events/{eid}/{action}"),
                json!({"leaseId":stale}),
                409,
            )
            .await;
    }
    owner
        .call(
            "POST",
            &format!("/events/{eid}/renew"),
            json!({"leaseId":current,"leaseSeconds":1}),
            200,
        )
        .await;
    let start = Instant::now();
    let woken = owner
        .call("POST", "/events/pull", json!({"waitSeconds":20}), 200)
        .await;
    assert_eq!(woken["events"][0]["eventId"], eid);
    assert!(
        start.elapsed() < Duration::from_secs(5),
        "{:?}",
        start.elapsed()
    );
}

struct Receiver {
    url: String,
    posts: tokio::sync::mpsc::UnboundedReceiver<Value>,
    gate: Arc<tokio::sync::Semaphore>,
}

impl Receiver {
    async fn open(permits: usize) -> Self {
        let (sender, posts) = tokio::sync::mpsc::unbounded_channel();
        let gate = Arc::new(tokio::sync::Semaphore::new(permits));
        let held = gate.clone();
        let app = axum::Router::new().route(
            "/hook",
            axum::routing::post(move |axum::Json(body): axum::Json<Value>| {
                let sender = sender.clone();
                let held = held.clone();
                async move {
                    sender.send(body).unwrap();
                    held.acquire().await.unwrap().forget();
                    axum::http::StatusCode::NO_CONTENT
                }
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}/hook", listener.local_addr().unwrap());
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        Self { url, posts, gate }
    }

    async fn next(&mut self, within: Duration) -> Option<Value> {
        tokio::time::timeout(within, self.posts.recv())
            .await
            .ok()
            .flatten()
    }
}

async fn serve(inbox: Inbox) -> (Client, tempfile::TempDir) {
    let Inbox {
        service,
        owner,
        dir,
    } = inbox;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    tokio::spawn(service.serve(listener));
    (owner, dir)
}

fn hooked(key: &str) -> Value {
    let mut input = command();
    input["conversationId"] = json!("hooked");
    input["idempotencyKey"] = json!(key);
    input
}

async fn answer(client: &Client, publisher: &Client, key: &str) -> String {
    let rid = publisher.call("POST", "/requests", hooked(key), 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    client
        .call(
            "POST",
            &format!("/requests/{rid}/answer"),
            submission(&rid),
            200,
        )
        .await["event"]["eventId"]
        .as_str()
        .unwrap()
        .to_owned()
}

#[tokio::test(flavor = "multi_thread")]
async fn webhooks_retry_until_acknowledged() {
    let mut receiver = Receiver::open(1000).await;
    let inbox = Inbox::with(Webhooks::AllowPrivate).await;
    inbox
        .owner
        .call(
            "PUT",
            "/conversations/hooked/route",
            json!({"transport":"webhook","webhookUrl":receiver.url}),
            200,
        )
        .await;
    let (owner, _dir) = serve(inbox).await;
    let eid = answer(&owner, &owner, "hook").await;
    let first = receiver.next(Duration::from_secs(5)).await.unwrap();
    assert_eq!(first["eventId"], eid);
    let second = receiver.next(Duration::from_secs(5)).await.unwrap();
    assert_eq!(second["eventId"], eid);
    let event = owner
        .call("GET", &format!("/events/{eid}"), Value::Null, 200)
        .await;
    assert_eq!(event["delivery"], "transportAccepted");
    owner
        .call(
            "POST",
            &format!("/events/{eid}/ack"),
            json!({"eventId":eid,"ownerConsumerId":event["ownerConsumerId"],
                "conversationId":"hooked"}),
            200,
        )
        .await;
    assert!(receiver.next(Duration::from_secs(4)).await.is_none());
}

#[tokio::test(flavor = "multi_thread")]
async fn webhook_dispatch_serializes_with_revocation() {
    let mut receiver = Receiver::open(0).await;
    let inbox = Inbox::with(Webhooks::AllowPrivate).await;
    let (device, device_id) = inbox.credential("owner_device").await;
    device
        .call(
            "PUT",
            "/conversations/hooked/route",
            json!({"transport":"webhook","webhookUrl":receiver.url}),
            200,
        )
        .await;
    let (owner, _dir) = serve(inbox).await;
    answer(&owner, &device, "revoked").await;
    receiver.next(Duration::from_secs(5)).await.unwrap();
    let revoker = owner.clone();
    let revoke = tokio::spawn(async move {
        revoker
            .call(
                "POST",
                &format!("/credentials/{device_id}/revoke"),
                json!({}),
                200,
            )
            .await
    });
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(!revoke.is_finished());
    receiver.gate.add_permits(1000);
    revoke.await.unwrap();
    assert!(receiver.next(Duration::from_secs(4)).await.is_none());
}

#[tokio::test(flavor = "multi_thread")]
async fn poll_only_and_private_destinations_never_dispatch() {
    let mut receiver = Receiver::open(1000).await;
    let inbox = Inbox::with(Webhooks::AllowPrivate).await;
    inbox
        .owner
        .call(
            "PUT",
            "/conversations/polled/route",
            json!({"transport":"pollOnly","webhookUrl":receiver.url}),
            400,
        )
        .await;
    inbox
        .owner
        .call(
            "PUT",
            "/conversations/hooked/route",
            json!({"transport":"webhook","webhookUrl":receiver.url}),
            200,
        )
        .await;
    inbox
        .sql("UPDATE conversation_routes SET transport='pollOnly'")
        .await;
    let (owner, _dir) = serve(inbox).await;
    answer(&owner, &owner, "polled").await;
    assert!(receiver.next(Duration::from_secs(3)).await.is_none());

    let inbox = Inbox::open().await;
    for url in [
        "http://127.0.0.1:9/hook",
        "http://localhost/hook",
        "http://10.1.2.3/",
    ] {
        inbox
            .owner
            .call(
                "PUT",
                "/conversations/hooked/route",
                json!({"transport":"webhook","webhookUrl":url}),
                400,
            )
            .await;
    }
    inbox
        .owner
        .call(
            "PUT",
            "/conversations/hooked/route",
            json!({"transport":"webhook","webhookUrl":"https://hooks.example/a"}),
            200,
        )
        .await;
    inbox
        .sql(&format!(
            "UPDATE conversation_routes SET webhook_url='{}'",
            receiver.url
        ))
        .await;
    let (owner, dir) = serve(inbox).await;
    answer(&owner, &owner, "private").await;
    let start = Instant::now();
    while number(
        dir.path(),
        "SELECT count(*) FROM delivery_events WHERE last_error IS NOT NULL",
    )
    .await
        == 0
    {
        assert!(start.elapsed() < Duration::from_secs(10));
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(receiver.next(Duration::from_millis(500)).await.is_none());
}
