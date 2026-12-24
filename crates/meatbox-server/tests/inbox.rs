mod support;
use axum::body::{Body, Bytes};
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

fn assert_links(value: &Value, account: &str, id: &str) {
    assert_eq!(
        value["cardUrl"],
        format!("meatbox://request?account={account}&id={id}")
    );
    assert_eq!(
        value["openUrl"],
        format!("https://meatbox.app/request#account={account}&id={id}")
    );
}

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

async fn ask(client: &Client, rid: &str, body: Value, key: &str, expected: u16) -> Value {
    let path = format!("/requests/{rid}/clarifications");
    let (status, data) = client
        .send(
            "POST",
            &path,
            Body::from(body.to_string()),
            &[("idempotency-key", key)],
        )
        .await;
    assert_eq!(status, expected, "POST {path} {data}");
    data
}

fn revised(request: &Value, question: &str) -> Value {
    let mut replacement = request.clone();
    let next = replacement["revision"]["revision"].as_u64().unwrap() + 1;
    replacement["revision"]["revision"] = json!(next);
    replacement["revision"]["changeSummary"] = json!("Reworded the question");
    replacement["presentation"]["question"] = json!(question);
    redigested(replacement)
}

fn redigested(mut request: Value) -> Value {
    let typed: meatbox_core::DecisionRequest = serde_json::from_value(request.clone()).unwrap();
    request["revision"]["contentDigest"] =
        json!(meatbox_core::canonical_content_digest(&typed).unwrap());
    request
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
            for (step, command) in commands.into_iter().enumerate() {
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
                let result = if action == "clarifications" {
                    ask(caller, &rid, body, &format!("ask-{step}"), expected).await
                } else {
                    caller
                        .call("POST", &format!("/requests/{rid}/{action}"), body, expected)
                        .await
                };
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
    let branch = owner
        .call(
            "PUT",
            &path,
            draft_put(0, draft_doc(&account, &rid, "branch")),
            409,
        )
        .await["savedConflictBranchId"]
        .clone();
    let cursor = owner.call("GET", "/sync/snapshot", Value::Null, 200).await["cursor"].clone();
    owner
        .call(
            "DELETE",
            &format!("{path}?baseRevision=1&branchId=main&expectedVersion=1"),
            Value::Null,
            204,
        )
        .await;
    let deleted = owner.call("GET", &read, Value::Null, 200).await;
    assert_eq!(deleted["draftVersion"], 2);
    assert_eq!(deleted["conflictBranches"][0]["branchId"], branch);
    assert_eq!(deleted["conflictBranches"].as_array().unwrap().len(), 1);
    let cleared = &deleted["draft"];
    assert_eq!(
        keys(cleared),
        [
            "accountId",
            "baseRevision",
            "items",
            "requestId",
            "scopeExtensions",
            "updatedAt"
        ]
    );
    assert_eq!(cleared["items"], json!([]));
    let page = owner
        .call("GET", &format!("/sync?cursor={cursor}"), Value::Null, 200)
        .await;
    let synced: Vec<&Value> = page["changes"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|change| change.get("draft"))
        .collect();
    assert_eq!(synced, [&deleted]);
    let snapshot = owner.call("GET", "/sync/snapshot", Value::Null, 200).await;
    assert_eq!(snapshot["drafts"], json!([deleted]));

    let delayed = owner
        .call(
            "PUT",
            &path,
            draft_put(1, draft_doc(&account, &rid, "delayed")),
            409,
        )
        .await;
    assert_eq!(delayed["code"], "draft_conflict");
    assert_eq!(delayed["currentVersion"], 2);
    assert_eq!(&delayed["currentDraft"], cleared);
    let after = owner.call("GET", &read, Value::Null, 200).await;
    assert_eq!(&after["draft"], cleared);
    assert_eq!(after["conflictBranches"].as_array().unwrap().len(), 2);

    let recreated = draft_doc(&account, &rid, "two");
    let second = owner
        .call("PUT", &path, draft_put(2, recreated.clone()), 200)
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
    let delete_conflict = owner
        .call(
            "DELETE",
            &format!("{path}?baseRevision=1&branchId=main&expectedVersion=0"),
            Value::Null,
            409,
        )
        .await;
    assert_eq!(
        keys(&delete_conflict),
        ["code", "conflictBranches", "currentDraft", "currentVersion"]
    );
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
    let current = owner
        .call("GET", &format!("/requests/{other}"), Value::Null, 200)
        .await["request"]
        .clone();
    let replacement = revised(&current, "Choose a warmer color");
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
    owner
        .call(
            "DELETE",
            &format!("{path}?baseRevision=1&branchId=main&expectedVersion=1"),
            Value::Null,
            204,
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
    assert_eq!(snapshot["drafts"][0]["draftVersion"], 2);
    assert_eq!(snapshot["drafts"][0]["draft"]["items"], json!([]));
    assert!(snapshot["drafts"][0]["draft"].get("generalNote").is_none());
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
        "draft":draft,"draftConflict":conflict,"draftDeleteConflict":delete_conflict,
        "answerReceipt":answer_receipt,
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
    let detail = owner
        .call("GET", &format!("/requests/{rid}"), Value::Null, 200)
        .await;
    let account = account_id(owner).await;
    assert_links(&detail, &account, &rid);
    let request = detail["request"].clone();
    let replacement = revised(&request, "Choose a cooler color");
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
    assert_links(&revised, &account, &rid);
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
    let account = account_id(owner).await;
    let id = created["requestId"].as_str().unwrap();
    assert_links(&created, &account, id);
    let remove_links = "UPDATE idempotency_keys SET result_json =
        json_remove(result_json, '$.cardUrl', '$.openUrl')";
    inbox.sql(remove_links).await;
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
    assert_links(&replay, &account, id);
    assert_eq!(replay["replayed"], true);
    assert_eq!(replay["requestId"], created["requestId"]);

    let mut staged = command();
    staged["project"] = json!("renamed");
    staged["mode"] = json!("staged");
    staged["idempotencyKey"] = json!("staged");
    let staged = owner.call("POST", "/requests", staged, 200).await;
    let rid = staged["requestId"].as_str().unwrap();
    assert_links(&staged, &account, rid);
    let publish = format!("/requests/{rid}/publish");
    let published = owner
        .call("POST", &publish, json!({"revision":1}), 200)
        .await;
    assert_links(&published, &account, rid);
    inbox.sql(remove_links).await;
    assert_eq!(published["published"], true);
    owner
        .call(
            "POST",
            &format!("/requests/{rid}/answer"),
            submission(rid),
            200,
        )
        .await;
    let retry = owner
        .call("POST", &publish, json!({"revision":1}), 200)
        .await;
    assert_links(&retry, &account, rid);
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
    let event = ask(
        owner,
        &rid,
        json!({"baseRevision":1,"text":"Which?"}),
        "ask",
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
            404,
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
    let question = ask(
        owner,
        &rid,
        json!({"baseRevision":1,"text":"Which undertone?"}),
        "ask",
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
    let tmp = inbox.dir.path().join("blobs/.tmp");
    let parts = || {
        std::fs::read_dir(&tmp)
            .unwrap()
            .filter(|entry| {
                let name = entry.as_ref().unwrap().file_name();
                name.to_string_lossy().starts_with(&format!("{uid}."))
            })
            .count()
    };
    let path = format!("/uploads/{uid}");
    let (chunks, stream) = tokio::sync::mpsc::channel::<Result<Bytes, std::io::Error>>(1);
    let body = Body::from_stream(futures_util::stream::unfold(stream, |mut stream| async {
        stream.recv().await.map(|chunk| (chunk, stream))
    }));
    let writer = inbox.owner.clone();
    let target = path.clone();
    let stalled = tokio::spawn(async move { writer.raw("PUT", &target, body).await.0 });
    for chunk in [b"a", b"b"] {
        chunks.send(Ok(Bytes::from_static(chunk))).await.unwrap();
    }
    assert_eq!(parts(), 1);
    inbox.owner.call("DELETE", &path, Value::Null, 204).await;
    assert_eq!(stalled.await.unwrap(), 404);
    assert_eq!(parts(), 0);
    drop(chunks);
    let retry = init(&inbox.owner).await;
    let retry = format!("/uploads/{}", retry["uploadId"].as_str().unwrap());
    assert_eq!(
        inbox.owner.raw("PUT", &retry, Body::from("abc")).await.0,
        204
    );

    let orphan = inbox.dir.path().join("blobs/.tmp/upl_orphan.part");
    std::fs::write(&orphan, b"partial").unwrap();
    let shard = inbox
        .dir
        .path()
        .join("blobs")
        .join(account_id(&inbox.owner).await);
    let kept = shard.join(&digest()[7..9]).join(&digest()[7..]);
    let lost = hex::encode(Sha256::digest(b"lost"));
    let unlinked = shard.join(&lost[..2]).join(&lost);
    std::fs::create_dir_all(unlinked.parent().unwrap()).unwrap();
    std::fs::write(&unlinked, b"lost").unwrap();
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
    assert!(!unlinked.exists());
    assert!(kept.exists());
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
    tokio::spawn(service.serve(listener, std::future::pending()));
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
async fn webhook_includes_the_origin_and_selected_choice_without_changing_the_answer() {
    let mut receiver = Receiver::open(1).await;
    let (owner, _dir) = serve(Inbox::with(Webhooks::AllowPrivate).await).await;
    let mut input = hooked("thread");
    let origin = "t3-thread://v2/env/thread";
    input["presentation"]["threadUrl"] = json!(origin);
    input["returnRoute"] = json!({"transport":"webhook","webhookUrl":receiver.url,
        "verifiedConversationLink":"t3-thread://v2/env/other"});
    input["interaction"] = json!({"kind":"choice","allowCustomResponse":false,
        "optionalScopes":[],"choices":[
            {"id":"a","label":"A","effect":"Use A","attachmentIds":[]},
            {"id":"b","label":"B","effect":"Use B","attachmentIds":[]}]});
    let published = owner.call("POST", "/requests", input, 200).await;
    let rid = published["requestId"].as_str().unwrap();
    let mut answer = submission(rid);
    answer["answer"] = json!({"kind":"choice","selectedChoiceId":"b","scopes":[]});
    let result = owner
        .call("POST", &format!("/requests/{rid}/answer"), answer, 200)
        .await;
    let wake = receiver.next(Duration::from_secs(5)).await.unwrap();
    assert_eq!(wake["requestId"], rid);
    assert_eq!(
        wake["account"],
        published["request"]["authority"]["recipientId"]
    );
    assert_eq!(wake["threadUrl"], origin);
    assert_eq!(wake["choice"], "b");
    assert_eq!(wake["payload"], result["event"]["payload"]);
    assert!(!wake.to_string().contains(&receiver.url));
}

fn linked(key: &str, receiver: &Receiver, link: &str) -> Value {
    let mut input = hooked(key);
    input["presentation"]["threadUrl"] = json!(link);
    input["returnRoute"] = json!({"transport":"webhook","webhookUrl":receiver.url});
    input
}

#[tokio::test(flavor = "multi_thread")]
async fn pending_webhook_events_keep_the_thread_link_of_their_revision() {
    let mut receiver = Receiver::open(0).await;
    let (owner, _dir) = serve(Inbox::with(Webhooks::AllowPrivate).await).await;
    let first = "t3-thread://v2/env/first";
    let published = owner
        .call(
            "POST",
            "/requests",
            linked("pending", &receiver, first),
            200,
        )
        .await;
    let rid = published["requestId"].as_str().unwrap();
    let question = json!({"baseRevision":1,"text":"Which?"});
    let event = ask(&owner, rid, question, "pending", 200).await["event"]["eventId"].clone();
    let wake = receiver.next(Duration::from_secs(5)).await.unwrap();
    assert_eq!(
        (&wake["eventId"], &wake["threadUrl"]),
        (&event, &json!(first))
    );
    let second = "t3-thread://v2/env/second";
    let mut replacement = revised(&published["request"], "Which one?");
    replacement["presentation"]["threadUrl"] = json!(second);
    owner
        .call(
            "POST",
            &format!("/requests/{rid}/revisions"),
            json!({"requestId":rid,"baseRevision":1,"replyToEventId":event,
                "replacement":replacement}),
            200,
        )
        .await;
    let stored = owner
        .call(
            "GET",
            &format!("/requests/{rid}/revisions/2"),
            Value::Null,
            200,
        )
        .await;
    assert_eq!(stored["request"]["presentation"]["threadUrl"], second);
    receiver.gate.add_permits(1000);
    let retried = receiver.next(Duration::from_secs(5)).await.unwrap();
    assert_eq!(
        (&retried["eventId"], &retried["threadUrl"]),
        (&event, &json!(first))
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn revisions_that_omit_the_thread_link_keep_the_origin() {
    let mut receiver = Receiver::open(1000).await;
    let (owner, _dir) = serve(Inbox::with(Webhooks::AllowPrivate).await).await;
    let origin = "t3-thread://v2/env/origin";
    let published = owner
        .call("POST", "/requests", linked("kept", &receiver, origin), 200)
        .await;
    let rid = published["requestId"].as_str().unwrap();
    let mut replacement = revised(&published["request"], "Ship now?");
    replacement["presentation"]
        .as_object_mut()
        .unwrap()
        .remove("threadUrl");
    owner
        .call(
            "POST",
            &format!("/requests/{rid}/revisions"),
            json!({"requestId":rid,"baseRevision":1,"replacement":replacement}),
            200,
        )
        .await;
    let stored = owner
        .call(
            "GET",
            &format!("/requests/{rid}/revisions/2"),
            Value::Null,
            200,
        )
        .await;
    assert_eq!(stored["request"]["presentation"]["threadUrl"], origin);
    let mut answer = submission(rid);
    answer["baseRevision"] = json!(2);
    owner
        .call("POST", &format!("/requests/{rid}/answer"), answer, 200)
        .await;
    let wake = receiver.next(Duration::from_secs(5)).await.unwrap();
    assert_eq!(wake["threadUrl"], origin);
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
async fn revocation_does_not_wait_for_an_inflight_webhook() {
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
    let path = format!("/credentials/{device_id}/revoke");
    let revoke = owner.call("POST", &path, json!({}), 200);
    tokio::time::timeout(Duration::from_secs(1), revoke)
        .await
        .unwrap();
    receiver.gate.add_permits(1000);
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

async fn answered(client: &Client, key: &str) -> String {
    let rid = client.create_with(key).await;
    let mut input = submission(&rid);
    input["idempotencyKey"] = json!(key);
    client
        .call("POST", &format!("/requests/{rid}/answer"), input, 200)
        .await["event"]["eventId"]
        .as_str()
        .unwrap()
        .to_owned()
}

#[tokio::test]
async fn sync_pages_and_event_polls_honor_caller_bounds() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let saved = answered(owner, "saved").await;
    let accepted = answered(owner, "accepted").await;
    inbox
        .sql(&format!(
            "UPDATE delivery_events SET delivery='transportAccepted' WHERE event_id='{accepted}'"
        ))
        .await;
    owner
        .call("GET", "/sync?cursor=0&limit=501", Value::Null, 200)
        .await;
    owner
        .call("GET", "/sync?cursor=0&limit=0", Value::Null, 400)
        .await;
    let listed = owner
        .call("GET", "/events?waitSeconds=31", Value::Null, 200)
        .await;
    assert_eq!(listed["events"].as_array().unwrap().len(), 2);
    let pulled = owner
        .call(
            "POST",
            "/events/pull",
            json!({"waitSeconds":31,"state":"transportAccepted"}),
            200,
        )
        .await;
    let ids: Vec<&Value> = pulled["events"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| &e["eventId"])
        .collect();
    assert_eq!(ids, [&json!(accepted)]);
    for body in [
        json!({"state":"acknowledged"}),
        json!({"state":"retired"}),
        json!({"state":"lost"}),
        json!({"leaseSeconds":0}),
        json!({"waitSeconds":u64::MAX}),
    ] {
        let error = owner.call("POST", "/events/pull", body, 400).await;
        assert_eq!(error["code"], "invalid_request");
    }
    let pending = owner
        .call("POST", "/events/pull", json!({"state":"saved"}), 200)
        .await;
    assert_eq!(pending["events"][0]["eventId"], saved);
}

#[tokio::test]
async fn route_changes_need_the_route_grant_and_a_capable_successor() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let (publish_only, _) = inbox.granted("publisher", json!(["publish"])).await;
    let mut input = command();
    input["conversationId"] = json!("polled");
    publish_only
        .call("POST", "/requests", input.clone(), 200)
        .await;
    input["idempotencyKey"] = json!("same");
    input["returnRoute"] = json!({"transport":"pollOnly"});
    publish_only
        .call("POST", "/requests", input.clone(), 200)
        .await;
    input["idempotencyKey"] = json!("webhook");
    input["returnRoute"] = json!({"transport":"webhook","webhookUrl":"https://hooks.example/a"});
    publish_only
        .call("POST", "/requests", input.clone(), 403)
        .await;
    input["mode"] = json!("staged");
    input["idempotencyKey"] = json!("staged");
    input.as_object_mut().unwrap().remove("returnRoute");
    let staged = publish_only.call("POST", "/requests", input, 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    publish_only
        .call(
            "POST",
            &format!("/requests/{staged}/publish"),
            json!({"revision":1,"returnRoute":{"transport":"webhook",
                "webhookUrl":"https://hooks.example/a"}}),
            403,
        )
        .await;

    let demo =
        owner.call("GET", "/projects", Value::Null, 200).await["projects"][0]["projectId"].clone();
    owner
        .call("POST", "/projects", json!({"slug":"other"}), 201)
        .await;
    let limited = owner
        .call(
            "POST",
            "/credentials",
            json!({"credentialKind":"publisher","label":"limited",
                "allowedOperations":["*"],"allowedProjectIds":[demo]}),
            201,
        )
        .await["credentialId"]
        .clone();
    let mut shared = command();
    shared["conversationId"] = json!("shared");
    shared["idempotencyKey"] = json!("shared-demo");
    let rid = owner.call("POST", "/requests", shared.clone(), 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    shared["project"] = json!("other");
    shared["idempotencyKey"] = json!("shared-other");
    owner.call("POST", "/requests", shared, 200).await;
    let mut answer = submission(&rid);
    answer["idempotencyKey"] = json!("shared");
    let event = owner
        .call("POST", &format!("/requests/{rid}/answer"), answer, 200)
        .await["event"]
        .clone();
    owner
        .call(
            "PUT",
            "/conversations/shared/route",
            json!({"ownerConsumerId":limited,"handoff":true}),
            403,
        )
        .await;
    let unchanged = owner
        .call(
            "GET",
            &format!("/events/{}", event["eventId"].as_str().unwrap()),
            Value::Null,
            200,
        )
        .await;
    assert_eq!(unchanged["ownerConsumerId"], event["ownerConsumerId"]);
}

#[tokio::test]
async fn handoff_keeps_delivery_monotonic_for_the_successor() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let (original, _) = inbox.credential("publisher").await;
    let (successor, successor_id) = inbox.credential("publisher").await;
    let mut input = command();
    input["conversationId"] = json!("handed");
    let rid = original.call("POST", "/requests", input, 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    let eid = owner
        .call(
            "POST",
            &format!("/requests/{rid}/answer"),
            submission(&rid),
            200,
        )
        .await["event"]["eventId"]
        .as_str()
        .unwrap()
        .to_owned();
    inbox
        .sql("UPDATE delivery_events SET delivery='transportAccepted'")
        .await;
    let cursor = owner.call("GET", "/sync/snapshot", Value::Null, 200).await["cursor"].clone();
    original
        .call(
            "PUT",
            "/conversations/handed/route",
            json!({"ownerConsumerId":successor_id,"handoff":true}),
            200,
        )
        .await;
    let page = owner
        .call("GET", &format!("/sync?cursor={cursor}"), Value::Null, 200)
        .await;
    assert!(page["changes"]
        .as_array()
        .unwrap()
        .iter()
        .all(|change| change["deliveryState"]["delivery"] != "saved"));
    let pulled = successor.call("POST", "/events/pull", json!({}), 200).await["events"][0].clone();
    assert_eq!(pulled["eventId"], eid);
    assert_eq!(pulled["delivery"], "transportAccepted");
    assert_eq!(pulled["ownerConsumerId"], successor_id);
    let acknowledged = successor
        .call(
            "POST",
            &format!("/events/{eid}/ack"),
            json!({"eventId":eid,"ownerConsumerId":successor_id,"conversationId":"handed"}),
            200,
        )
        .await;
    assert_eq!(acknowledged["delivery"], "acknowledged");
}

fn attachments() -> Value {
    json!([{"id":"item","mediaType":"text/plain",
        "accessibleDescription":"text","blindSafe":true,
        "availability":{"kind":"present","byteSize":3,"digest":digest()}}])
}

fn blob() -> String {
    format!("/blobs/{}", &digest()[7..])
}

async fn stage_attached(author: &Client) -> String {
    let upload = init(author).await;
    let path = format!("/uploads/{}", upload["uploadId"].as_str().unwrap());
    assert_eq!(author.raw("PUT", &path, Body::from("abc")).await.0, 204);
    let mut staged = command();
    staged["mode"] = json!("staged");
    staged["evidence"]["attachments"] = attachments();
    author.call("POST", "/requests", staged, 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned()
}

#[tokio::test]
async fn staged_attachments_stay_private_until_published() {
    let inbox = Inbox::open().await;
    let (author, _) = inbox.credential("publisher").await;
    let (peer, _) = inbox.credential("publisher").await;
    let rid = stage_attached(&author).await;
    let blob = blob();
    peer.call("GET", &blob, Value::Null, 404).await;
    assert_eq!(init(&peer).await["status"], "uploadRequired");
    let mut reuse = command();
    reuse["idempotencyKey"] = json!("reuse");
    reuse["evidence"]["attachments"] = attachments();
    let error = peer.call("POST", "/requests", reuse.clone(), 422).await;
    assert_eq!(error["code"], "missing_blob");
    assert_eq!(
        inbox.owner.call("GET", &blob, Value::Null, 200).await,
        "abc"
    );
    author
        .call(
            "POST",
            &format!("/requests/{rid}/publish"),
            json!({"revision":1}),
            200,
        )
        .await;
    assert_eq!(peer.call("GET", &blob, Value::Null, 200).await, "abc");
    assert_eq!(init(&peer).await["status"], "alreadyPresent");
    peer.call("POST", "/requests", reuse, 200).await;
}

#[tokio::test]
async fn collected_blob_reads_as_missing() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let upload = init(owner).await;
    let path = format!("/uploads/{}", upload["uploadId"].as_str().unwrap());
    assert_eq!(owner.raw("PUT", &path, Body::from("abc")).await.0, 204);
    let hex = &digest()[7..];
    let account = account_id(owner).await;
    let file = inbox
        .dir
        .path()
        .join(format!("blobs/{account}/{}/{hex}", &hex[..2]));
    std::fs::remove_file(file).unwrap();
    let error = owner
        .call("GET", &format!("/blobs/{hex}"), Value::Null, 404)
        .await;
    assert_eq!(error["code"], "not_found");
}

#[tokio::test]
async fn ask_back_requires_an_idempotency_key() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let rid = owner.create().await;
    let body = json!({"requestId":rid,"baseRevision":1,"text":"Which?"});
    owner
        .call(
            "POST",
            &format!("/requests/{rid}/clarifications"),
            body.clone(),
            400,
        )
        .await;
    ask(owner, &rid, body, "", 400).await;
    let snapshot = owner.call("GET", "/sync/snapshot", Value::Null, 200).await;
    assert_eq!(snapshot["deliveryStates"], json!([]));
    assert_eq!(snapshot["requests"][0]["revision"]["state"], "open");
}

#[tokio::test]
async fn compact_list_and_search_report_expiry() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let account = account_id(owner).await;
    let expired = owner.create_with("expired").await;
    let live = owner.create_with("live").await;
    inbox
        .sql(&format!(
            "UPDATE request_revisions SET request_json=json_set(request_json,
            '$.revision.expiresAt','2000-01-01T00:00:00Z') WHERE request_id='{expired}'"
        ))
        .await;
    for path in ["/requests", "/search?q=Palette"] {
        let items = owner.call("GET", path, Value::Null, 200).await["requests"].clone();
        let find = |rid: &str| {
            items
                .as_array()
                .unwrap()
                .iter()
                .find(|item| item["requestId"] == rid)
                .unwrap()
                .clone()
        };
        let stale = find(&expired);
        assert_links(&stale, &account, &expired);
        assert_eq!(stale["state"], "expired", "{path}");
        assert_eq!(stale["expiresAt"], "2000-01-01T00:00:00Z");
        let open = find(&live);
        assert_links(&open, &account, &live);
        assert_eq!(open["state"], "open");
        assert_eq!(open["interactionKind"], "response");
        assert_eq!(open["threadUrl"], "https://inbox.example.invalid/t/palette");
        assert!(open["verifiedConversationLink"].is_null());
        assert!(open.get("expiresAt").is_none());
    }
}

fn permission_command() -> Value {
    json!({"mode":"publish","project":"demo","idempotencyKey":"grant",
        "explicitProjectConfirmed":true,"expiresAt":"2099-01-01T00:00:00Z",
        "presentation":{"question":"Approve the eight takes?","title":"Recording",
            "threadUrl":"https://inbox.example.invalid/t/recording"},
        "evidence":{"attachments":[]},
        "interaction":{"kind":"permission","action":"Record eight takes",
            "executorId":"recorder","batchId":"takes","batchRevision":3,
            "batchDigest":format!("sha256:{}", "a".repeat(64)),
            "payer":"Atelier","vendor":"Studio","unit":"take","quantity":8,
            "immutableInputs":[format!("sha256:{}", "b".repeat(64))],
            "perItemCap":{"amount":"1.25","currency":"USD"},
            "totalCap":{"amount":"10.00","currency":"USD"},
            "feesIncluded":true,"maxRetries":0,"refusalOutcome":"Skip recording."}})
}

#[tokio::test]
async fn permission_revisions_validate_the_submitted_replacement() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let rid = owner
        .call("POST", "/requests", permission_command(), 200)
        .await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    let request = owner
        .call("GET", &format!("/requests/{rid}"), Value::Null, 200)
        .await["request"]
        .clone();
    let path = format!("/requests/{rid}/revisions");
    let replacement = revised(&request, "Approve nine takes?");
    let mut future = replacement.clone();
    future["schemaVersion"] = json!(2);
    let mut forged = replacement.clone();
    forged["revision"]["contentDigest"] = json!(format!("sha256:{}", "0".repeat(64)));
    for bad in [future, forged] {
        owner
            .call(
                "POST",
                &path,
                json!({"requestId":rid,"baseRevision":1,"replacement":bad}),
                422,
            )
            .await;
    }
    let (_, other_publisher) = inbox.credential("publisher").await;
    let mut outcome = replacement.clone();
    outcome["outcome"] = json!({"kind":"cancelled"});
    let mut terminal = replacement.clone();
    terminal["revision"]["state"] = json!("cancelled");
    let mut impostor = replacement.clone();
    impostor["authority"]["publisherId"] = json!(other_publisher);
    let mut unconfirmed = replacement.clone();
    unconfirmed["authority"]["explicitProjectConfirmed"] = json!(false);
    let mut waiting = replacement.clone();
    waiting["revision"]["state"] = json!("waitingForReply");
    let at: meatbox_core::Timestamp = "2026-01-01T00:00:00Z".parse().unwrap();
    for (bad, code) in [
        (outcome, "validation_failed"),
        (terminal, "validation_failed"),
        (redigested(impostor), "invalid_replacement"),
        (redigested(unconfirmed), "validation_failed"),
        (waiting, "invalid_replacement"),
    ] {
        let error = owner
            .call(
                "POST",
                &path,
                json!({"requestId":rid,"baseRevision":1,"replacement":bad}),
                422,
            )
            .await;
        assert_eq!(error["code"], code, "{bad}");
        if code == "validation_failed" {
            assert_eq!(
                error["issues"],
                json!(meatbox_core::validate_publish(&bad, at))
            );
        }
    }
    assert_eq!(
        owner
            .call("GET", &format!("/requests/{rid}"), Value::Null, 200)
            .await["request"],
        request
    );
    let accepted = owner
        .call(
            "POST",
            &path,
            json!({"requestId":rid,"baseRevision":1,"replacement":replacement}),
            200,
        )
        .await;
    assert_eq!(accepted["revision"], 2);
    assert_eq!(
        accepted["request"]["authority"]["explicitProjectConfirmed"],
        true
    );
    owner
        .call(
            "POST",
            &format!("/requests/{rid}/answer"),
            json!({"requestId":rid,"baseRevision":2,"idempotencyKey":"decline",
                "answer":{"kind":"permission","decision":{"kind":"decline"}}}),
            200,
        )
        .await;
    let found = owner
        .call("GET", "/search?q=decline", Value::Null, 200)
        .await["requests"]
        .clone();
    assert_eq!(found[0]["requestId"], rid);
    assert_eq!(found.as_array().unwrap().len(), 1);
}

#[tokio::test]
async fn staged_cancel_keeps_blob_private() {
    let inbox = Inbox::open().await;
    let (author, _) = inbox.credential("publisher").await;
    let (peer, _) = inbox.credential("publisher").await;
    let rid = stage_attached(&author).await;
    author
        .call(
            "POST",
            &format!("/requests/{rid}/cancel"),
            json!({"requestId":rid,"baseRevision":1,"reason":"Not needed"}),
            200,
        )
        .await;
    peer.call("GET", &blob(), Value::Null, 404).await;
    assert_eq!(init(&peer).await["status"], "uploadRequired");
}

#[tokio::test]
async fn dropped_staged_revision_blob_stays_private() {
    let inbox = Inbox::open().await;
    let (author, _) = inbox.credential("publisher").await;
    let (peer, _) = inbox.credential("publisher").await;
    let rid = stage_attached(&author).await;
    let mut request = author
        .call("GET", &format!("/requests/{rid}"), Value::Null, 200)
        .await["request"]
        .clone();
    request["evidence"]["attachments"] = json!([]);
    author
        .call(
            "POST",
            &format!("/requests/{rid}/revisions"),
            json!({"requestId":rid,"baseRevision":1,
                "replacement":revised(&request, "Choose without the sample")}),
            200,
        )
        .await;
    author
        .call(
            "POST",
            &format!("/requests/{rid}/publish"),
            json!({"revision":2}),
            200,
        )
        .await;
    peer.call("GET", &blob(), Value::Null, 404).await;
    assert_eq!(author.call("GET", &blob(), Value::Null, 200).await, "abc");
}

#[tokio::test]
async fn owner_publish_into_narrower_route_is_forbidden() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let demo =
        owner.call("GET", "/projects", Value::Null, 200).await["projects"][0]["projectId"].clone();
    owner
        .call("POST", "/projects", json!({"slug":"other"}), 201)
        .await;
    let row = owner
        .call(
            "POST",
            "/credentials",
            json!({"credentialKind":"publisher","label":"limited",
                "allowedOperations":["*"],"allowedProjectIds":[demo]}),
            201,
        )
        .await;
    let limited = Client {
        router: inbox.service.router(),
        token: row["token"].as_str().unwrap().into(),
    };
    let mut input = command();
    input["conversationId"] = json!("narrow");
    limited.call("POST", "/requests", input.clone(), 200).await;
    input["project"] = json!("other");
    input["idempotencyKey"] = json!("other");
    let error = owner.call("POST", "/requests", input, 403).await;
    assert_eq!(error["code"], "forbidden");
    input = command();
    input["conversationId"] = json!("narrow");
    input["idempotencyKey"] = json!("demo");
    owner.call("POST", "/requests", input, 200).await;
}

#[tokio::test]
async fn stale_main_draft_delete_conflicts() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let account = account_id(owner).await;
    let rid = owner.create().await;
    let path = format!("/requests/{rid}/drafts");
    let read = format!("{path}?baseRevision=1");
    let delete = |version: Option<u64>, status: u16| {
        let query = version.map_or(String::new(), |v| format!("&expectedVersion={v}"));
        let target = format!("{path}?baseRevision=1&branchId=main{query}");
        async move { owner.call("DELETE", &target, Value::Null, status).await }
    };
    owner
        .call(
            "PUT",
            &path,
            draft_put(0, draft_doc(&account, &rid, "first")),
            200,
        )
        .await;
    assert_eq!(delete(None, 400).await["code"], "invalid_request");
    delete(Some(1), 204).await;
    let edit = draft_doc(&account, &rid, "edit");
    owner
        .call("PUT", &path, draft_put(2, edit.clone()), 200)
        .await;
    let conflict = delete(Some(1), 409).await;
    assert_eq!(
        conflict,
        json!({"code":"draft_conflict","currentVersion":3,"currentDraft":edit,
            "conflictBranches":[]})
    );
    assert_eq!(
        owner.call("GET", &read, Value::Null, 200).await["draft"],
        edit
    );
    delete(Some(3), 204).await;
    delete(Some(1), 204).await;
    let after = owner.call("GET", &read, Value::Null, 200).await;
    assert_eq!(after["draftVersion"], 4);
    assert_eq!(after["draft"]["items"], json!([]));
}

#[tokio::test]
async fn search_finds_cancelled_outcomes() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let cancelled = owner.create_with("cancelled").await;
    let superseded = owner.create_with("superseded").await;
    let replacement = owner.create_with("replacement").await;
    let elsewhere = owner.create_with("elsewhere").await;
    for (rid, extra) in [
        (&cancelled, json!({})),
        (&superseded, json!({"replacementRequestId":replacement})),
        (&elsewhere, json!({"handledElsewhere":true})),
    ] {
        let mut body = json!({"requestId":rid,"baseRevision":1,"reason":"Moved on"});
        body.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        owner
            .call("POST", &format!("/requests/{rid}/cancel"), body, 200)
            .await;
    }
    for (q, rid) in [
        ("cancelled", &cancelled),
        ("superseded", &superseded),
        ("handledElsewhere", &elsewhere),
    ] {
        let found = owner
            .call("GET", &format!("/search?q={q}"), Value::Null, 200)
            .await["requests"]
            .clone();
        assert_eq!(found, json!([found[0]]), "{q}");
        assert_eq!(found[0]["requestId"], json!(rid), "{q}");
    }
}

#[tokio::test]
async fn blob_if_none_match_lists() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let upload = init(owner).await;
    let path = format!("/uploads/{}", upload["uploadId"].as_str().unwrap());
    assert_eq!(owner.raw("PUT", &path, Body::from("abc")).await.0, 204);
    let tag = format!("W/\"{}\", \"x\"", &digest()[7..]);
    for (headers, status) in [
        (vec![tag.as_str()], 304),
        (vec!["\"x\"", tag.as_str()], 304),
        (vec!["\"x\", W/\"y\""], 200),
    ] {
        let headers: Vec<_> = headers.into_iter().map(|v| ("if-none-match", v)).collect();
        let (code, _) = owner.send("GET", &blob(), Body::empty(), &headers).await;
        assert_eq!(code, status, "{headers:?}");
    }
}

#[tokio::test]
async fn create_rejects_unsupported_schema_version() {
    let inbox = Inbox::open().await;
    let mut input = command();
    input["schemaVersion"] = json!(2);
    let error = inbox.owner.call("POST", "/requests", input, 422).await;
    assert!(
        error.to_string().contains("unsupported_schema_version"),
        "{error}"
    );
    assert_eq!(
        inbox.owner.call("GET", "/requests", Value::Null, 200).await["requests"],
        json!([])
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn dropping_serve_releases_the_data_directory() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let Inbox {
        service,
        owner,
        dir,
    } = Inbox::open().await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let address = listener.local_addr().unwrap();
    let serving = tokio::spawn(service.serve(listener, std::future::pending()));
    let mut stream = tokio::net::TcpStream::connect(address).await.unwrap();
    stream
        .write_all(b"GET /health HTTP/1.1\r\nHost: inbox\r\nConnection: close\r\n\r\n")
        .await
        .unwrap();
    let mut health = String::new();
    stream.read_to_string(&mut health).await.unwrap();
    assert!(health.starts_with("HTTP/1.1 200"), "{health}");
    serving.abort();
    assert!(serving.await.unwrap_err().is_cancelled());
    drop(owner);
    let start = Instant::now();
    while Service::open(
        dir.path().into(),
        "https://inbox.example".into(),
        false,
        Webhooks::PublicOnly,
    )
    .await
    .is_err()
    {
        assert!(start.elapsed() < Duration::from_secs(5));
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

#[tokio::test]
async fn publishing_into_an_inactive_consumer_route_is_forbidden() {
    for change in ["revoked", "expired"] {
        let inbox = Inbox::open().await;
        let owner = &inbox.owner;
        let (device, device_id) = inbox.credential("owner_device").await;
        let mut first = command();
        first["conversationId"] = json!("routed");
        device.call("POST", "/requests", first.clone(), 200).await;
        let mut staged = first.clone();
        staged["mode"] = json!("staged");
        staged["idempotencyKey"] = json!("staged");
        let rid = owner.call("POST", "/requests", staged, 200).await["requestId"]
            .as_str()
            .unwrap()
            .to_owned();
        if change == "revoked" {
            owner
                .call(
                    "POST",
                    &format!("/credentials/{device_id}/revoke"),
                    json!({}),
                    200,
                )
                .await;
        } else {
            inbox
                .sql(&format!(
                    "UPDATE credentials SET expires_at=1 WHERE credential_id='{device_id}'"
                ))
                .await;
        }
        let mut later = first.clone();
        later["idempotencyKey"] = json!("later");
        owner.call("POST", "/requests", later, 403).await;
        owner
            .call(
                "POST",
                &format!("/requests/{rid}/publish"),
                json!({"revision":1}),
                403,
            )
            .await;
    }
}

#[tokio::test]
async fn search_finds_the_answered_outcome() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let rid = owner.create().await;
    let found = |q: &'static str| async move {
        owner
            .call("GET", &format!("/search?q={q}"), Value::Null, 200)
            .await["requests"]
            .clone()
    };
    assert_eq!(found("answered").await, json!([]));
    owner
        .call(
            "POST",
            &format!("/requests/{rid}/answer"),
            submission(&rid),
            200,
        )
        .await;
    let found = found("answered").await;
    assert_eq!(found.as_array().unwrap().len(), 1);
    assert_eq!(found[0]["requestId"], rid);
}

#[tokio::test]
async fn blob_ranges_honor_if_range() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let upload = init(owner).await;
    let path = format!("/uploads/{}", upload["uploadId"].as_str().unwrap());
    assert_eq!(owner.raw("PUT", &path, Body::from("abc")).await.0, 204);
    let tag = format!("\"{}\"", &digest()[7..]);
    for (validator, status, body) in [
        (tag.clone(), 206, "bc"),
        (format!("W/{tag}"), 200, "abc"),
        ("\"other\"".into(), 200, "abc"),
        ("Mon, 01 Jan 2024 00:00:00 GMT".into(), 200, "abc"),
    ] {
        let headers = [("range", "bytes=1-"), ("if-range", validator.as_str())];
        let (code, data) = owner.send("GET", &blob(), Body::empty(), &headers).await;
        assert_eq!((code, data), (status, json!(body)), "{validator}");
    }
}

#[tokio::test]
async fn retried_conflicting_draft_save_reuses_its_branch() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let account = account_id(owner).await;
    let rid = owner.create().await;
    let path = format!("/requests/{rid}/drafts");
    owner
        .call(
            "PUT",
            &path,
            draft_put(0, draft_doc(&account, &rid, "main")),
            200,
        )
        .await;
    let cursor = owner.call("GET", "/sync/snapshot", Value::Null, 200).await["cursor"].clone();
    let copy = draft_put(0, draft_doc(&account, &rid, "copy"));
    let first = owner.call("PUT", &path, copy.clone(), 409).await;
    let retry = owner.call("PUT", &path, copy, 409).await;
    assert_eq!(
        first["savedConflictBranchId"],
        retry["savedConflictBranchId"]
    );
    assert_eq!(first["conflictBranches"], retry["conflictBranches"]);
    assert_eq!(retry["conflictBranches"].as_array().unwrap().len(), 1);
    let page = owner
        .call("GET", &format!("/sync?cursor={cursor}"), Value::Null, 200)
        .await;
    let drafts = page["changes"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|change| change.get("draft").is_some())
        .count();
    assert_eq!(drafts, 1);
    let snapshot = owner.call("GET", "/sync/snapshot", Value::Null, 200).await;
    assert_eq!(
        snapshot["drafts"][0]["conflictBranches"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
}

#[tokio::test]
async fn webhook_urls_are_stored_in_ascii_form() {
    let inbox = Inbox::with(Webhooks::PublicOnly).await;
    let owner = &inbox.owner;
    let route = "/conversations/idn/route";
    for target in [
        "https://münchen.example/hook",
        "https://xn--mnchen-3ya.example/hook",
    ] {
        let registered = owner
            .call(
                "PUT",
                route,
                json!({"transport":"webhook","webhookUrl":target}),
                200,
            )
            .await;
        assert_eq!(registered["routeVersion"], 1);
    }
    let path = inbox.dir.path().join("meatbox.sqlite3");
    let stored: String = tokio::task::spawn_blocking(move || {
        rusqlite::Connection::open(path)
            .unwrap()
            .query_row("SELECT webhook_url FROM conversation_routes", [], |r| {
                r.get(0)
            })
            .unwrap()
    })
    .await
    .unwrap();
    assert_eq!(stored, "https://xn--mnchen-3ya.example/hook");
}

#[tokio::test]
async fn revisions_report_the_publish_diagnostics_of_the_submitted_json() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let rid = owner.create().await;
    let request = owner
        .call("GET", &format!("/requests/{rid}"), Value::Null, 200)
        .await["request"]
        .clone();
    let path = format!("/requests/{rid}/revisions");
    let replacement = revised(&request, "Choose a shade");
    let mut zero = replacement.clone();
    zero["schemaVersion"] = json!(0);
    let mut unknown = replacement.clone();
    unknown["presentation"]["subtitle"] = json!("extra");
    let mut reference = replacement.clone();
    reference["revision"]["state"] = json!("reference");
    let at: meatbox_core::Timestamp = "2026-01-01T00:00:00Z".parse().unwrap();
    for bad in [zero, unknown, reference, json!("replacement")] {
        let error = owner
            .call(
                "POST",
                &path,
                json!({"requestId":rid,"baseRevision":1,"replacement":bad}),
                422,
            )
            .await;
        assert_eq!(error["code"], "validation_failed");
        assert_eq!(
            error["issues"],
            json!(meatbox_core::validate_publish(&bad, at)),
            "{bad}"
        );
    }
    let issues = meatbox_core::validate_publish(&json!({"schemaVersion":0}), at);
    assert_eq!(issues[0].code, "invalid_schema_version");
    assert_eq!(
        owner
            .call("GET", &format!("/requests/{rid}"), Value::Null, 200)
            .await["request"],
        request
    );
}

#[tokio::test]
async fn revising_into_an_inactive_consumer_route_is_forbidden() {
    for change in ["revoked", "expired"] {
        let inbox = Inbox::open().await;
        let owner = &inbox.owner;
        let (device, device_id) = inbox.credential("owner_device").await;
        let mut first = command();
        first["conversationId"] = json!("routed");
        device.call("POST", "/requests", first.clone(), 200).await;
        let mut later = first.clone();
        later["idempotencyKey"] = json!("later");
        let rid = owner.call("POST", "/requests", later, 200).await["requestId"]
            .as_str()
            .unwrap()
            .to_owned();
        let request = owner
            .call("GET", &format!("/requests/{rid}"), Value::Null, 200)
            .await["request"]
            .clone();
        if change == "revoked" {
            owner
                .call(
                    "POST",
                    &format!("/credentials/{device_id}/revoke"),
                    json!({}),
                    200,
                )
                .await;
        } else {
            inbox
                .sql(&format!(
                    "UPDATE credentials SET expires_at=1 WHERE credential_id='{device_id}'"
                ))
                .await;
        }
        owner
            .call(
                "POST",
                &format!("/requests/{rid}/revisions"),
                json!({"requestId":rid,"baseRevision":1,
                    "replacement":revised(&request, "Choose a shade")}),
                403,
            )
            .await;
        assert_eq!(
            owner
                .call("GET", &format!("/requests/{rid}"), Value::Null, 200)
                .await["request"],
            request,
            "{change}"
        );
    }
}

#[tokio::test]
async fn multiple_byte_ranges_return_the_whole_blob() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let content = "abcdefghij";
    let hex = hex::encode(Sha256::digest(content));
    let upload = owner
        .call(
            "POST",
            "/uploads/init",
            json!({"project":"demo","operationKind":"publish",
                "files":[{"digest":format!("sha256:{hex}"),"byteSize":10,
                    "mediaType":"text/plain"}]}),
            200,
        )
        .await["uploads"][0]["uploadId"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(
        owner
            .raw("PUT", &format!("/uploads/{upload}"), Body::from(content))
            .await
            .0,
        204
    );
    for (range, status, body) in [
        ("bytes=0-1, 3-4", 200, content),
        ("bytes=0-1,3-4", 200, content),
        ("items=0-1", 200, content),
        ("bytes=3-4", 206, "de"),
        ("bytes=10-", 416, ""),
        ("bytes=4-3", 416, ""),
        ("bytes=0-99999999999999999999999", 206, content),
        ("bytes=-99999999999999999999999", 206, content),
        ("bytes=99999999999999999999999-", 416, ""),
        ("bytes=+1-2", 416, ""),
    ] {
        let (code, data) = owner
            .send(
                "GET",
                &format!("/blobs/{hex}"),
                Body::empty(),
                &[("range", range)],
            )
            .await;
        assert_eq!((code, data), (status, json!(body)), "{range}");
    }
}

#[tokio::test]
async fn retried_draft_save_after_a_lost_response_succeeds() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let account = account_id(owner).await;
    let rid = owner.create().await;
    let path = format!("/requests/{rid}/drafts");
    let save = draft_put(0, draft_doc(&account, &rid, "main"));
    let first = owner.call("PUT", &path, save.clone(), 200).await;
    let cursor = owner.call("GET", "/sync/snapshot", Value::Null, 200).await["cursor"].clone();
    let retry = owner.call("PUT", &path, save, 200).await;
    assert_eq!(retry, first);
    assert_eq!(retry["draftVersion"], 1);
    assert_eq!(retry["conflictBranches"], json!([]));
    let page = owner
        .call("GET", &format!("/sync?cursor={cursor}"), Value::Null, 200)
        .await;
    assert_eq!(page["changes"], json!([]));
    let changed = owner
        .call(
            "PUT",
            &path,
            draft_put(0, draft_doc(&account, &rid, "copy")),
            409,
        )
        .await;
    assert_eq!(changed["conflictBranches"].as_array().unwrap().len(), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn one_second_lease_survives_a_clock_second_boundary() {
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
    let offset = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .subsec_millis();
    tokio::time::sleep(Duration::from_millis(u64::from((1900 - offset) % 1000))).await;
    let leased = owner
        .call("POST", "/events/pull", json!({"leaseSeconds":1}), 200)
        .await["events"]
        .clone();
    assert_eq!(leased.as_array().unwrap().len(), 1);
    let granted = Instant::now();
    tokio::time::sleep(Duration::from_millis(200)).await;
    let stolen = owner
        .call("POST", "/events/pull", json!({"leaseSeconds":1}), 200)
        .await["events"]
        .clone();
    assert!(granted.elapsed() < Duration::from_secs(1));
    assert_eq!(stolen, json!([]));
    tokio::time::sleep(Duration::from_millis(1000)).await;
    let released = owner
        .call("POST", "/events/pull", json!({"leaseSeconds":1}), 200)
        .await["events"]
        .clone();
    assert_eq!(released[0]["eventId"], leased[0]["eventId"]);
}

#[tokio::test(flavor = "multi_thread")]
async fn active_uploads_extend_their_idle_deadline() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let active = init(owner).await["uploadId"].as_str().unwrap().to_owned();
    let idle = init(owner).await["uploadId"].as_str().unwrap().to_owned();
    inbox
        .sql("UPDATE staged_uploads SET expires_at=unixepoch()+2")
        .await;
    let (chunks, stream) = tokio::sync::mpsc::channel::<Result<Bytes, std::io::Error>>(1);
    let body = Body::from_stream(futures_util::stream::unfold(stream, |mut stream| async {
        stream.recv().await.map(|chunk| (chunk, stream))
    }));
    let writer = owner.clone();
    let target = format!("/uploads/{active}");
    let streaming = tokio::spawn(async move { writer.raw("PUT", &target, body).await.0 });
    chunks.send(Ok(Bytes::from_static(b"a"))).await.unwrap();
    let extended = "SELECT count(*) FROM staged_uploads WHERE expires_at>unixepoch()+3000";
    let start = Instant::now();
    while number(inbox.dir.path(), extended).await != 1 {
        assert!(start.elapsed() < Duration::from_secs(2));
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    tokio::time::sleep(Duration::from_secs(3)).await;
    for chunk in [b"b", b"c"] {
        chunks.send(Ok(Bytes::from_static(chunk))).await.unwrap();
    }
    drop(chunks);
    assert_eq!(streaming.await.unwrap(), 204);
    inbox.service.gc_expired_uploads().await.unwrap();
    assert_eq!(
        owner
            .raw("PUT", &format!("/uploads/{idle}"), Body::from("abc"))
            .await
            .0,
        404
    );
    assert_eq!(
        number(inbox.dir.path(), "SELECT count(*) FROM staged_uploads").await,
        1
    );
}

async fn staged(author: &Client, key: &str) -> String {
    let mut input = command();
    input["mode"] = json!("staged");
    input["idempotencyKey"] = json!(key);
    input["presentation"]["title"] = json!("Stagedword");
    author.call("POST", "/requests", input, 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned()
}

async fn titled(client: &Client, query: &str) -> Value {
    client.call("GET", query, Value::Null, 200).await["requests"].clone()
}

#[tokio::test]
async fn interactive_links_at_create_revise_publish_and_answer() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let mut input = command();
    input["presentation"]
        .as_object_mut()
        .unwrap()
        .remove("threadUrl");
    input["idempotencyKey"] = json!("unlinked");
    let mut consumer = input.clone();
    consumer["returnRoute"] = json!({"transport":"outboundConsumer"});
    let missing = owner.call("POST", "/requests", consumer, 422).await;
    assert_eq!(missing["issues"][0]["code"], "missing_conversation_link");
    let unlinked = owner.call("POST", "/requests", input, 200).await;
    assert_eq!(
        unlinked["request"]["presentation"]["threadUrl"],
        Value::Null
    );
    let created = owner.call("POST", "/requests", command(), 200).await;
    let rid = created["requestId"].as_str().unwrap();
    let path = format!("/requests/{rid}/revisions");
    let mut replacement = revised(&created["request"], "Again?");
    replacement["presentation"]["threadUrl"] = Value::Null;
    let mut update = json!({"requestId":rid,"baseRevision":1,"replacement":replacement});
    update["replacement"]["extra"] = json!(true);
    let failure = owner.call("POST", &path, update.clone(), 422).await;
    assert_eq!(failure["issues"][0]["code"], "unknown_field");
    update["replacement"]
        .as_object_mut()
        .unwrap()
        .remove("extra");
    let inherited = owner.call("POST", &path, update, 200).await;
    assert_eq!(
        inherited["request"]["presentation"]["threadUrl"],
        created["request"]["presentation"]["threadUrl"]
    );
    let other = "https://example.invalid/other";
    let mut replacement = revised(&inherited["request"], "One more?");
    replacement["presentation"]["threadUrl"] = json!(other);
    let changed = owner
        .call(
            "POST",
            &path,
            json!({"requestId":rid,"baseRevision":2,"replacement":replacement}),
            200,
        )
        .await;
    assert_eq!(changed["request"]["presentation"]["threadUrl"], other);
    let held = staged(owner, "held").await;
    let open = owner.create_with("legacy").await;
    inbox
        .sql(
            "UPDATE request_revisions SET request_json=json_remove(request_json,
        '$.presentation.threadUrl','$.returnRoute.verifiedConversationLink')",
        )
        .await;
    let publish = format!("/requests/{held}/publish");
    let missing = owner
        .call(
            "POST",
            &publish,
            json!({"revision":1,"returnRoute":{"transport":"outboundConsumer"}}),
            422,
        )
        .await;
    assert_eq!(missing["issues"][0]["code"], "missing_conversation_link");
    owner
        .call("POST", &publish, json!({"revision":1}), 200)
        .await;
    owner
        .call(
            "POST",
            &format!("/requests/{open}/answer"),
            submission(&open),
            200,
        )
        .await;
}

#[tokio::test]
async fn staged_requests_stay_private_to_peers() {
    let inbox = Inbox::open().await;
    let (author, _) = inbox.credential("publisher").await;
    let (peer, _) = inbox.credential("publisher").await;
    let rid = staged(&author, "staged").await;
    let detail = format!("/requests/{rid}");
    let revisions = format!("/requests/{rid}/revisions");
    let first = format!("/requests/{rid}/revisions/1");
    for path in [&detail, &revisions, &first] {
        peer.call("GET", path, Value::Null, 404).await;
        author.call("GET", path, Value::Null, 200).await;
        inbox.owner.call("GET", path, Value::Null, 200).await;
    }
    for query in ["/requests", "/search?q=Stagedword"] {
        assert_eq!(titled(&peer, query).await, json!([]), "{query}");
        assert_eq!(titled(&author, query).await[0]["requestId"], rid, "{query}");
        assert_eq!(
            titled(&inbox.owner, query).await[0]["requestId"],
            rid,
            "{query}"
        );
    }
    let request = author.call("GET", &detail, Value::Null, 200).await["request"].clone();
    author
        .call(
            "POST",
            &revisions,
            json!({"requestId":rid,"baseRevision":1,
                "replacement":revised(&request, "Choose a shade")}),
            200,
        )
        .await;
    author
        .call(
            "POST",
            &format!("/requests/{rid}/publish"),
            json!({"revision":2}),
            200,
        )
        .await;
    let visible = peer.call("GET", &revisions, Value::Null, 200).await["revisions"].clone();
    assert_eq!(visible.as_array().unwrap().len(), 1);
    assert_eq!(visible[0]["revision"]["revision"], 2);
    peer.call("GET", &first, Value::Null, 404).await;
    peer.call("GET", &format!("{revisions}/2"), Value::Null, 200)
        .await;
    let all = author.call("GET", &revisions, Value::Null, 200).await["revisions"].clone();
    assert_eq!(all.as_array().unwrap().len(), 2);
}

#[tokio::test]
async fn blob_files_are_private() {
    use std::os::unix::fs::PermissionsExt;
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let upload = init(owner).await;
    let path = format!("/uploads/{}", upload["uploadId"].as_str().unwrap());
    assert_eq!(owner.raw("PUT", &path, Body::from("abc")).await.0, 204);
    let blobs = inbox.dir.path().join("blobs");
    let hex = &digest()[7..];
    let account = blobs.join(account_id(owner).await);
    let shard = account.join(&hex[..2]);
    for path in [
        blobs.clone(),
        blobs.join(".tmp"),
        account.clone(),
        shard.clone(),
        shard.join(hex),
    ] {
        let mode = std::fs::metadata(&path).unwrap().permissions().mode();
        assert_eq!(mode & 0o077, 0, "{} {mode:o}", path.display());
    }
}

#[tokio::test]
async fn create_ignores_caller_project_display() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let baseline = owner.call("POST", "/requests", command(), 200).await["request"]["presentation"]
        ["projectDisplay"]
        .clone();
    assert!(baseline.is_string());
    let mut input = command();
    input["idempotencyKey"] = json!("elsewhere");
    input["presentation"]["projectDisplay"] = json!("Elsewhere");
    let receipt = owner.call("POST", "/requests", input, 200).await;
    assert_eq!(
        receipt["request"]["presentation"]["projectDisplay"],
        baseline
    );
    let rid = receipt["requestId"].as_str().unwrap();
    for (path, pointer) in [
        (
            format!("/requests/{rid}"),
            "/request/presentation/projectDisplay",
        ),
        (
            format!("/requests/{rid}/revisions/1"),
            "/request/presentation/projectDisplay",
        ),
        (
            format!("/requests/{rid}/revisions"),
            "/revisions/0/presentation/projectDisplay",
        ),
    ] {
        let data = owner.call("GET", &path, Value::Null, 200).await;
        assert_eq!(data.pointer(pointer), Some(&baseline), "{path}");
    }
}

fn blind_rank() -> Value {
    let item = |id: &str| {
        json!({"id":id,"mediaType":"text/plain","accessibleDescription":id,"blindSafe":true,
            "availability":{"kind":"present","byteSize":3,"digest":digest()}})
    };
    let variant =
        |id: &str| json!({"id":id,"displayLabel":id,"attachmentId":id,"attachmentDigest":digest()});
    let mut input = command();
    input["idempotencyKey"] = json!("blind");
    input["evidence"]["attachments"] = json!([item("left"), item("right")]);
    input["interaction"] = json!({"kind":"rank","sourceRevision":1,"blind":true,
        "completion":"all","allowNoPreference":false,"permittedExceptions":[],
        "sets":[{"id":"pair","variants":[variant("left"),variant("right")]}]});
    input
}

#[tokio::test]
async fn clarification_anchors_are_checked() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let upload = init(owner).await;
    let path = format!("/uploads/{}", upload["uploadId"].as_str().unwrap());
    assert_eq!(owner.raw("PUT", &path, Body::from("abc")).await.0, 204);
    let mut input = command();
    input["evidence"]["attachments"] = attachments();
    let rid = owner.call("POST", "/requests", input, 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    let blind = owner.call("POST", "/requests", blind_rank(), 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    let question = |anchors: Value| json!({"baseRevision":1,"text":"Which?","anchors":anchors});
    ask(owner, &rid, question(json!(["nope"])), "unknown", 400).await;
    ask(owner, &rid, question(json!(["item", "item"])), "twice", 400).await;
    ask(owner, &blind, question(json!(["left"])), "blind", 400).await;
    let asked = ask(owner, &rid, question(json!(["item"])), "valid", 200).await;
    assert_eq!(asked["event"]["payload"]["anchors"], json!(["item"]));
}

#[tokio::test(flavor = "multi_thread")]
async fn chunk_before_expiry_extends_the_upload() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let upload = init(owner).await["uploadId"].as_str().unwrap().to_owned();
    let offset = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .subsec_millis();
    tokio::time::sleep(Duration::from_millis(u64::from((1050 - offset) % 1000))).await;
    inbox
        .sql("UPDATE staged_uploads SET expires_at=unixepoch()+1")
        .await;
    let database = inbox.dir.path().join("meatbox.sqlite3");
    let (locked, held) = tokio::sync::oneshot::channel();
    let holder = tokio::task::spawn_blocking(move || {
        let conn = rusqlite::Connection::open(database).unwrap();
        conn.execute_batch("BEGIN IMMEDIATE").unwrap();
        locked.send(()).unwrap();
        std::thread::sleep(Duration::from_millis(2500));
        conn.execute_batch("COMMIT").unwrap();
    });
    held.await.unwrap();
    let status = owner
        .raw("PUT", &format!("/uploads/{upload}"), Body::from("abc"))
        .await
        .0;
    holder.await.unwrap();
    assert_eq!(status, 204);
}

#[tokio::test]
async fn pull_lease_starts_after_the_read() {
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
    let before = time::OffsetDateTime::now_utc();
    let leased = owner
        .call("POST", "/events/pull", json!({"leaseSeconds":1}), 200)
        .await["events"]
        .clone();
    let until = time::OffsetDateTime::parse(
        leased[0]["leaseUntil"].as_str().unwrap(),
        &time::format_description::well_known::Rfc3339,
    )
    .unwrap();
    assert!(until >= before + time::Duration::seconds(1) - time::Duration::milliseconds(1));
    let again = owner
        .call("POST", "/events/pull", json!({"leaseSeconds":1}), 200)
        .await["events"]
        .clone();
    assert_eq!(again, json!([]));
}

#[tokio::test]
async fn deleted_conflict_branch_orders_and_does_not_conflict() {
    let inbox = Inbox::open().await;
    let owner = &inbox.owner;
    let account = account_id(owner).await;
    let rid = owner.create().await;
    let path = format!("/requests/{rid}/drafts");
    let read = format!("{path}?baseRevision=1");
    owner
        .call(
            "PUT",
            &path,
            draft_put(0, draft_doc(&account, &rid, "main")),
            200,
        )
        .await;
    let branch = owner
        .call(
            "PUT",
            &path,
            draft_put(0, draft_doc(&account, &rid, "branch")),
            409,
        )
        .await["savedConflictBranchId"]
        .as_str()
        .unwrap()
        .to_owned();
    let cursor = owner.call("GET", "/sync/snapshot", Value::Null, 200).await["cursor"].clone();
    let remove = format!("{path}?baseRevision=1&branchId={branch}");
    owner.call("DELETE", &remove, Value::Null, 204).await;
    let after = owner.call("GET", &read, Value::Null, 200).await;
    assert_eq!(after["draftVersion"], 2);
    assert_eq!(after["conflictBranches"], json!([]));
    let page = owner
        .call("GET", &format!("/sync?cursor={cursor}"), Value::Null, 200)
        .await;
    assert_eq!(page["changes"][0]["draft"]["draftVersion"], 2, "{page}");
    owner.call("DELETE", &remove, Value::Null, 204).await;
    assert_eq!(
        owner.call("GET", &read, Value::Null, 200).await["draftVersion"],
        2
    );
    let saved = owner
        .call(
            "PUT",
            &path,
            draft_put(1, draft_doc(&account, &rid, "offline")),
            200,
        )
        .await;
    assert_eq!(saved["draftVersion"], 3);
    owner
        .call(
            "PUT",
            &path,
            draft_put(1, draft_doc(&account, &rid, "stale")),
            409,
        )
        .await;
}

async fn blob_bytes(client: &Client, hex: &str) -> (u16, Bytes) {
    let request = axum::http::Request::get(format!("/v1/blobs/{hex}"))
        .header("authorization", format!("Bearer {}", client.token))
        .header("x-meatbox-schema-version", "1")
        .body(Body::empty())
        .unwrap();
    let response = tower::ServiceExt::oneshot(client.router.clone(), request)
        .await
        .unwrap();
    let status = response.status().as_u16();
    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    (status, body)
}

#[tokio::test]
async fn answered_build_check_screenshot_survives_gc_for_paired_devices() {
    let inbox = Inbox::open().await;
    let (phone, _) = inbox.granted("owner_device", json!(["manage"])).await;
    let (mac, _) = inbox.granted("owner_device", json!(["manage"])).await;
    let mut input = command();
    input["interaction"] = json!({"kind":"buildCheck","requiredBuild":"12.4",
        "checks":[{"id":"map","label":"Open map"}]});
    let rid = inbox.owner.call("POST", "/requests", input, 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    let png = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR synthetic screenshot";
    let hex = hex::encode(Sha256::digest(png));
    let digest = format!("sha256:{hex}");
    let files = json!([{"digest":digest,"byteSize":png.len(),"mediaType":"image/png"}]);
    phone
        .call(
            "POST",
            "/uploads/init",
            json!({"project":"demo","operationKind":"publish","files":files}),
            403,
        )
        .await;
    let upload = phone
        .call(
            "POST",
            "/uploads/init",
            json!({"project":"demo","operationKind":"buildCheck","files":files}),
            200,
        )
        .await["uploads"][0]["uploadId"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(
        phone
            .raw("PUT", &format!("/uploads/{upload}"), Body::from(&png[..]))
            .await
            .0,
        204
    );
    assert_eq!(blob_bytes(&mac, &hex).await.0, 200);
    phone
        .call(
            "POST",
            &format!("/requests/{rid}/answer"),
            json!({"requestId":rid,"baseRevision":1,"idempotencyKey":"check",
                "answer":{"kind":"buildCheck","observedBuild":"12.4","disposition":"approved",
                    "checks":[{"id":"map","result":"pass","attachmentIds":[digest]}]}}),
            200,
        )
        .await;
    inbox.sql("UPDATE staged_uploads SET expires_at=0").await;
    inbox.service.gc_expired_uploads().await.unwrap();
    let (status, bytes) = blob_bytes(&mac, &hex).await;
    assert_eq!(status, 200);
    assert_eq!(&bytes[..], &png[..]);
}

#[tokio::test]
async fn build_check_init_cannot_claim_a_peer_owners_private_upload() {
    let inbox = Inbox::open().await;
    let (peer, _) = inbox.granted("owner_device", json!(["*"])).await;
    let (mac, _) = inbox.granted("owner_device", json!(["manage"])).await;
    let bytes = b"private unattached evidence";
    let hex = hex::encode(Sha256::digest(bytes));
    let files = json!([{"digest":format!("sha256:{hex}"),"byteSize":bytes.len(),
        "mediaType":"text/plain"}]);
    let upload = peer
        .call(
            "POST",
            "/uploads/init",
            json!({"project":"demo","operationKind":"publish","files":files}),
            200,
        )
        .await["uploads"][0]["uploadId"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(
        peer.raw("PUT", &format!("/uploads/{upload}"), Body::from(&bytes[..]))
            .await
            .0,
        204
    );
    assert_eq!(blob_bytes(&mac, &hex).await.0, 404);
    let init = mac
        .call(
            "POST",
            "/uploads/init",
            json!({"project":"demo","operationKind":"buildCheck","files":files}),
            200,
        )
        .await;
    assert_eq!(init["uploads"][0]["status"], "uploadRequired");
    assert_eq!(blob_bytes(&mac, &hex).await.0, 404);
}

#[tokio::test]
async fn build_check_answer_rejects_an_unknown_screenshot() {
    let inbox = Inbox::open().await;
    let mut input = command();
    input["interaction"] = json!({"kind":"buildCheck","requiredBuild":"12.4",
        "checks":[{"id":"map","label":"Open map"}]});
    let rid = inbox.owner.call("POST", "/requests", input, 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    let digest = format!("sha256:{}", hex::encode(Sha256::digest(b"absent")));
    inbox
        .owner
        .call(
            "POST",
            &format!("/requests/{rid}/answer"),
            json!({"requestId":rid,"baseRevision":1,"idempotencyKey":"check",
                "answer":{"kind":"buildCheck","observedBuild":"12.4","disposition":"approved",
                    "checks":[{"id":"map","result":"pass","attachmentIds":[digest]}]}}),
            422,
        )
        .await;
}

async fn build_check_in(inbox: &Inbox, project: &str) -> String {
    let mut input = command();
    input["project"] = json!(project);
    input["idempotencyKey"] = json!(project);
    input["interaction"] = json!({"kind":"buildCheck","requiredBuild":"12.4",
        "checks":[{"id":"map","label":"Open map"}]});
    inbox.owner.call("POST", "/requests", input, 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned()
}

async fn stage_screenshot(device: &Client, project: &str, png: &[u8]) -> String {
    let digest = format!("sha256:{}", hex::encode(Sha256::digest(png)));
    let files = json!([{"digest":digest,"byteSize":png.len(),"mediaType":"image/png"}]);
    let staged = device
        .call(
            "POST",
            "/uploads/init",
            json!({"project":project,"operationKind":"buildCheck","files":files}),
            200,
        )
        .await;
    if let Some(upload) = staged["uploads"][0]["uploadId"].as_str() {
        let path = format!("/uploads/{upload}");
        assert_eq!(
            device.raw("PUT", &path, Body::from(png.to_vec())).await.0,
            204
        );
    }
    digest
}

fn screenshot_answer(rid: &str, digest: &str) -> Value {
    json!({"requestId":rid,"baseRevision":1,"idempotencyKey":rid,
        "answer":{"kind":"buildCheck","observedBuild":"12.4","disposition":"approved",
            "checks":[{"id":"map","result":"pass","attachmentIds":[digest]}]}})
}

#[tokio::test]
async fn build_check_answer_rejects_a_screenshot_staged_for_another_project() {
    let inbox = Inbox::open().await;
    let (phone, _) = inbox.granted("owner_device", json!(["manage"])).await;
    inbox
        .owner
        .call("POST", "/projects", json!({"slug":"other"}), 201)
        .await;
    let digest = stage_screenshot(&phone, "demo", b"\x89PNG private to demo").await;
    let rid = build_check_in(&inbox, "other").await;
    let path = format!("/requests/{rid}/answer");
    let error = phone
        .call("POST", &path, screenshot_answer(&rid, &digest), 422)
        .await;
    assert_eq!(error["code"], "missing_blob");
}

#[tokio::test]
async fn build_check_answer_keeps_another_projects_staged_screenshot() {
    let inbox = Inbox::open().await;
    let (phone, _) = inbox.granted("owner_device", json!(["manage"])).await;
    inbox
        .owner
        .call("POST", "/projects", json!({"slug":"other"}), 201)
        .await;
    let png = b"\x89PNG shared screenshot";
    let digest = stage_screenshot(&phone, "demo", png).await;
    stage_screenshot(&phone, "other", png).await;
    let demo = build_check_in(&inbox, "demo").await;
    let path = format!("/requests/{demo}/answer");
    phone
        .call("POST", &path, screenshot_answer(&demo, &digest), 200)
        .await;
    let uploaded = "SELECT COUNT(*) FROM staged_uploads s JOIN projects p USING(project_id)
        WHERE p.slug='other' AND s.status='uploaded'";
    assert_eq!(number(inbox.dir.path(), uploaded).await, 1);
    let other = build_check_in(&inbox, "other").await;
    let path = format!("/requests/{other}/answer");
    phone
        .call("POST", &path, screenshot_answer(&other, &digest), 200)
        .await;
}

#[tokio::test]
async fn owner_upload_init_does_not_reuse_another_projects_screenshot() {
    let inbox = Inbox::open().await;
    let (phone, _) = inbox.granted("owner_device", json!(["manage"])).await;
    inbox
        .owner
        .call("POST", "/projects", json!({"slug":"other"}), 201)
        .await;
    let png = b"\x89PNG staged only in demo";
    let digest = stage_screenshot(&phone, "demo", png).await;
    let files = json!([{"digest":digest,"byteSize":png.len(),"mediaType":"image/png"}]);
    let staged = phone
        .call(
            "POST",
            "/uploads/init",
            json!({"project":"other","operationKind":"buildCheck","files":files}),
            200,
        )
        .await;
    assert_eq!(staged["uploads"][0]["status"], "uploadRequired");
    let rid = build_check_in(&inbox, "other").await;
    let path = format!("/requests/{rid}/answer");
    let error = phone
        .call("POST", &path, screenshot_answer(&rid, &digest), 422)
        .await;
    assert_eq!(error["code"], "missing_blob");
}

#[tokio::test]
async fn build_check_answer_cannot_publish_another_publishers_staged_blob() {
    let inbox = Inbox::open().await;
    let (author, _) = inbox.credential("publisher").await;
    stage_attached(&author).await;
    let rid = build_check_in(&inbox, "demo").await;
    let path = format!("/requests/{rid}/answer");
    let error = inbox
        .owner
        .call("POST", &path, screenshot_answer(&rid, &digest()), 422)
        .await;
    assert_eq!(error["code"], "missing_blob");
    let (status, _) = inbox.owner.raw("GET", &blob(), Body::empty()).await;
    assert_eq!(status, 200);
    let staged = inbox
        .owner
        .call(
            "POST",
            "/uploads/init",
            json!({"project":"demo","operationKind":"buildCheck",
                "files":[{"digest":digest(),"byteSize":3,"mediaType":"text/plain"}]}),
            200,
        )
        .await;
    assert_eq!(staged["uploads"][0]["status"], "uploadRequired");
}

#[tokio::test]
async fn another_owner_device_submits_a_handed_off_screenshot() {
    let inbox = Inbox::open().await;
    let (phone, _) = inbox.granted("owner_device", json!(["manage"])).await;
    let (mac, _) = inbox.granted("owner_device", json!(["manage"])).await;
    let png = b"\x89PNG staged on the phone";
    let digest = stage_screenshot(&phone, "demo", png).await;
    let rid = build_check_in(&inbox, "demo").await;
    let path = format!("/requests/{rid}/answer");
    mac.call("POST", &path, screenshot_answer(&rid, &digest), 200)
        .await;
    let attached = "SELECT COUNT(*) FROM staged_uploads WHERE status='attached'";
    assert_eq!(number(inbox.dir.path(), attached).await, 1);
    let (status, bytes) = blob_bytes(&mac, &digest[7..]).await;
    assert_eq!(status, 200);
    assert_eq!(&bytes[..], &png[..]);
}

#[tokio::test]
async fn reply_files_are_claimed_on_answer_and_correction() {
    let inbox = Inbox::open().await;
    let (phone, _) = inbox.granted("owner_device", json!(["manage"])).await;
    let (mac, _) = inbox.granted("owner_device", json!(["manage"])).await;
    let rid = inbox.owner.create().await;
    let mut previous = None;
    for bytes in ["first", "replacement"] {
        let hex = hex::encode(Sha256::digest(bytes));
        let file = json!({"digest":format!("sha256:{hex}"),"byteSize":bytes.len(),
            "filename":"reply.txt","mediaType":"text/plain"});
        let mut init = json!({"project":"demo","operationKind":"replyAttachment","files":[file]});
        init["files"][0]["byteSize"] = json!(meatbox_core::MAX_REPLY_ATTACHMENT_BYTES + 1);
        phone.call("POST", "/uploads/init", init.clone(), 413).await;
        init["files"][0] = file.clone();
        let plan = phone.call("POST", "/uploads/init", init, 200).await;
        let path = format!(
            "/uploads/{}",
            plan["uploads"][0]["uploadId"].as_str().unwrap()
        );
        assert_eq!(
            phone
                .raw("PUT", &path, Body::from(format!("{bytes}!")))
                .await
                .0,
            413
        );
        assert_eq!(phone.raw("PUT", &path, Body::from(bytes)).await.0, 204);
        assert_eq!(blob_bytes(&mac, &hex).await.0, 200);
        let mut body = submission(&rid);
        body["idempotencyKey"] = json!(bytes);
        body["answer"]["attachments"] = json!([file]);
        let route = if previous.is_some() {
            "correct"
        } else {
            "answer"
        };
        let path = format!("/requests/{rid}/{route}");
        let input = |body: Value| match &previous {
            None => body,
            Some(event) => json!({"supersedesEventId":event,"submission":body}),
        };
        let mut invalid = body.clone();
        invalid["answer"]["attachments"][0]["byteSize"] = json!(0);
        assert_eq!(
            mac.call("POST", &path, input(invalid), 422).await["code"],
            "missing_blob"
        );
        let receipt = mac.call("POST", &path, input(body), 200).await;
        previous = Some(receipt["event"]["eventId"].clone());
        inbox.sql("UPDATE staged_uploads SET expires_at=0").await;
        inbox.service.gc_expired_uploads().await.unwrap();
        assert_eq!(&blob_bytes(&mac, &hex).await.1[..], bytes.as_bytes());
    }
}
