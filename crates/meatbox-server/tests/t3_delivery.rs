use axum::{
    body::{to_bytes, Body},
    extract::State,
    http::{HeaderMap, Request, StatusCode},
    response::{IntoResponse, Response},
    routing::post,
    Json, Router,
};
use meatbox_server::{t3_credentials::Grant, Service, Webhooks};
use rusqlite::Connection;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::{net::TcpListener, sync::Notify};
use tower::ServiceExt;

const BEARER: &str = "synthetic-delivery-grant";
const PROJECT: &str = "project";
const THREAD: &str = "origin";
const LOCAL: &str = "local";

#[derive(Default)]
struct Peer {
    task: Value,
    edited: bool,
    failed_delete: bool,
    deletes: usize,
    pending: u32,
    approval_after_read: bool,
    missing: bool,
    bad_receipt: bool,
    reads: usize,
    messages: Vec<Value>,
    hooks: Vec<Value>,
    lost: bool,
    pause: Option<Arc<Notify>>,
    generation: u32,
    wrong_environment: bool,
    mode: Option<String>,
    interaction: Option<String>,
    ceiling: Option<String>,
    rotate_on_read: bool,
    delay: Duration,
    locked: bool,
}

type Shared = Arc<Mutex<Peer>>;

async fn remote(
    State(shared): State<Shared>,
    headers: HeaderMap,
    Json(rpc): Json<Value>,
) -> Response {
    assert_eq!(headers["authorization"], format!("Bearer {BEARER}"));
    let delay = shared.lock().unwrap().delay;
    if !delay.is_zero() && rpc["params"]["name"] != "t3_thread_send" {
        tokio::time::sleep(delay).await;
    }
    let mut pause = None;
    let result = match rpc["method"].as_str().unwrap() {
        "initialize" => json!({"protocolVersion":"2025-06-18"}),
        "notifications/initialized" => return StatusCode::ACCEPTED.into_response(),
        "tools/call" => {
            let mut peer = shared.lock().unwrap();
            let args = &rpc["params"]["arguments"];
            let data = match rpc["params"]["name"].as_str().unwrap() {
                "t3_environment_read" => {
                    if args["environmentId"] == "offline" {
                        return StatusCode::SERVICE_UNAVAILABLE.into_response();
                    }
                    let env = args["environmentId"].as_str().unwrap_or(LOCAL);
                    json!({"environmentId":if peer.wrong_environment{"wrong"}else{env}})
                }
                "list_scheduled_tasks" => {
                    let mut task = peer.task.clone();
                    if peer.edited && peer.reads > 0 {
                        task["prompt"] = json!("edited");
                    }
                    json!({"tasks":[task]})
                }
                "delete_scheduled_task" => {
                    peer.deletes += 1;
                    if peer.failed_delete {
                        return StatusCode::SERVICE_UNAVAILABLE.into_response();
                    }
                    json!({"scheduledTaskId":args["scheduledTaskId"],"deleted":true})
                }
                "orchestrator_capabilities" => {
                    json!({"runtimeMode":"auto","interactionMode":"default"})
                }
                "t3_thread_read" => {
                    assert_eq!(args["threadId"], THREAD);
                    assert_eq!(args["limit"], 1);
                    assert_eq!(args["runLimit"], 1);
                    assert_eq!(args["maxCharsPerItem"], 1);
                    peer.reads += 1;
                    if std::mem::take(&mut peer.rotate_on_read) {
                        peer.generation += 1;
                    }
                    let pending = peer.pending;
                    if peer.approval_after_read {
                        peer.pending = 1;
                    }
                    json!({"thread":{"projectId":PROJECT,"threadId":THREAD,
                        "runtimeMode":peer.mode.as_deref().unwrap_or("auto"),
                        "interactionMode":peer.interaction.as_deref().unwrap_or("plan"),
                        "pendingRequestCount":pending,"archived":false}})
                }
                "t3_thread_send" => {
                    assert_eq!(
                        headers["T3-Mode-Limit"],
                        peer.ceiling.as_deref().unwrap_or("auto/plan")
                    );
                    assert_eq!(args["mode"], "queue");
                    assert_eq!(args["threadId"], THREAD);
                    assert!(!args["message"].as_str().unwrap().contains("private"));
                    peer.messages.push(args.clone());
                    pause = peer.pause.take();
                    if peer.lost {
                        return StatusCode::BAD_GATEWAY.into_response();
                    }
                    let thread = if peer.bad_receipt { "other" } else { THREAD };
                    json!({"delivery":"queued","threadId":thread,"messageId":"m","runId":"r"})
                }
                name => panic!("unexpected T3 call {name}"),
            };
            json!({"structuredContent":data})
        }
        method => panic!("unexpected MCP method {method}"),
    };
    if let Some(wait) = pause {
        wait.notified().await;
    }
    (
        [("Mcp-Session-Id", "session")],
        Json(json!({"jsonrpc":"2.0","id":rpc["id"],"result":result})),
    )
        .into_response()
}

struct Fixture {
    app: Router,
    owner: String,
    agent: String,
    environment: String,
    origin: String,
    peer: Shared,
    db: Connection,
    dir: tempfile::TempDir,
}

async fn wait(mut check: impl FnMut() -> bool) {
    tokio::time::timeout(Duration::from_secs(5), async {
        while !check() {
            tokio::time::sleep(Duration::from_millis(10)).await
        }
    })
    .await
    .unwrap();
}

async fn open(dir: &tempfile::TempDir) -> Service {
    Service::open(
        dir.path().into(),
        "https://inbox.example".into(),
        true,
        Webhooks::AllowPrivate,
    )
    .await
    .unwrap()
}

impl Fixture {
    async fn new(environment: &str) -> Self {
        let peer = Shared::default();
        let t3 = Router::new()
            .route("/mcp", post(remote).delete(|| async { StatusCode::OK }))
            .route(
                "/v1/hooks/{endpoint}/{task}/{token}",
                post(
                    |State(peer): State<Shared>, Json(body): Json<Value>| async move {
                        peer.lock().unwrap().hooks.push(body);
                        StatusCode::ACCEPTED
                    },
                ),
            )
            .with_state(peer.clone());
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        tokio::spawn(async move { axum::serve(listener, t3).await.unwrap() });
        let dir = tempfile::tempdir().unwrap();
        let state = peer.clone();
        let endpoint = format!("{origin}/mcp");
        let service = open(&dir).await.with_t3_credentials(Arc::new(move |_| {
            if state.lock().unwrap().locked {
                return Err(std::io::ErrorKind::PermissionDenied.into());
            }
            if state.lock().unwrap().missing {
                return Ok(None);
            }
            let generation = state.lock().unwrap().generation;
            let bytes = json!({"token":BEARER,"endpoint":endpoint,"environmentId":LOCAL,
                "grantGeneration":format!("aaaaaaaa-1111-2222-3333-{generation:012}"),
                "expiresAt":4102444800_i64})
            .to_string();
            Ok(Grant::read(bytes.as_bytes()))
        }));
        let db = Connection::open(dir.path().join("meatbox.sqlite3")).unwrap();
        let mut f = Self {
            app: service.router(),
            owner: service.bootstrap_token.clone().unwrap(),
            agent: String::new(),
            peer,
            environment: environment.into(),
            origin,
            db,
            dir,
        };
        let project = f.post("/v1/projects", json!({"slug":"demo"})).await;
        let install = f
            .post(
                "/v1/t3/installations",
                json!({"environmentId":environment,
            "projects":{(PROJECT):project["projectId"]}}),
            )
            .await;
        f.agent = install["token"].as_str().unwrap().into();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        tokio::spawn(service.serve(listener, std::future::pending()));
        f
    }
    async fn api(&self, method: &str, path: &str, body: impl Into<Body>) -> Value {
        let token = if path == "/mcp" {
            &self.agent
        } else {
            &self.owner
        };
        self.authenticated(token, method, path, body).await
    }
    async fn authenticated(
        &self,
        token: &str,
        method: &str,
        path: &str,
        body: impl Into<Body>,
    ) -> Value {
        let (status, value) = self.send(token, method, path, body).await;
        assert!(status.is_success(), "{path} {status} {value}");
        value
    }
    async fn send(
        &self,
        token: &str,
        method: &str,
        path: &str,
        body: impl Into<Body>,
    ) -> (StatusCode, Value) {
        let mut req = Request::builder()
            .method(method)
            .uri(path)
            .header("Authorization", format!("Bearer {token}"))
            .header("content-type", "application/json")
            .header("x-meatbox-schema-version", "1");
        if path.ends_with("/clarifications") {
            req = req.header("idempotency-key", "clarify")
        }
        let response = self
            .app
            .clone()
            .oneshot(req.body(body.into()).unwrap())
            .await
            .unwrap();
        let status = response.status();
        let bytes = to_bytes(response.into_body(), usize::MAX).await.unwrap();
        let value = if bytes.is_empty() {
            Value::Null
        } else {
            serde_json::from_slice(&bytes).unwrap()
        };
        (status, value)
    }
    async fn post(&self, path: &str, body: Value) -> Value {
        self.api("POST", path, body.to_string()).await
    }
    fn context(&self) -> Value {
        json!({"environmentId":self.environment,"threadId":THREAD,"projectId":PROJECT})
    }
    async fn rpc(&self, name: &str, mut args: Value) -> Value {
        args["context"] = self.context();
        let result = self
            .post(
                "/mcp",
                json!({"jsonrpc":"2.0","id":1,"method":"tools/call",
            "params":{"name":name,"arguments":args}}),
            )
            .await;
        assert!(result["result"]["isError"].is_boolean(), "{result}");
        result["result"]["structuredContent"].clone()
    }
    async fn ask(&self, key: &str) -> Value {
        self.rpc(
            "ask",
            json!({"idempotencyKey":key,"manifest":{"presentation":{"title":"Test",
            "question":"What?"},"evidence":{"attachments":[]},"interaction":{"kind":"response"}}}),
        )
        .await
    }
    async fn staged(&self, hook: bool) -> Value {
        let result = self.ask("first").await;
        assert_eq!(result["state"], "staged", "{result}");
        let setup = if hook {
            &result["setup"]
        } else {
            &result["setup"]["outbound"]
        };
        self.binding(&result["requestId"], setup, hook)
    }
    fn binding(&self, request: &Value, setup: &Value, hook: bool) -> Value {
        let mut task = setup["schedule_task"].clone();
        let id = format!(
            "scheduled-task:command:mcp:namespace:schedule-task:{}",
            task["clientRequestId"].as_str().unwrap()
        );
        task["scheduledTaskId"] = json!(id);
        task["projectId"] = json!(PROJECT);
        task["boundThreadId"] = json!(THREAD);
        task["lastRunStatus"] = json!("never");
        task["nextRunAt"] = Value::Null;
        let mut args = json!({"requestId":request,"revision":1,"scheduledTaskId":id});
        if hook {
            assert_eq!(task["schedule"]["dedupe"]["replayKey"], "{{body.eventId}}");
            task["schedule"]["signature"] = Value::Null;
            args["webhookUrl"] = json!(format!(
                "{}/v1/hooks/0123456789abcdef/{}/test",
                self.origin,
                meatbox_core::t3_segment(&id).unwrap()
            ));
        } else {
            args["nonce"] = setup["nonce"].clone();
            assert_eq!(args["nonce"].as_str().unwrap().len(), 43);
        }
        self.peer.lock().unwrap().task = task;
        args
    }
    async fn bind(&self, hook: bool) -> String {
        let args = self.staged(hook).await;
        let result = self.rpc("connect_return_route", args).await;
        assert_eq!(result["published"], true, "{result}");
        result["requestId"].as_str().unwrap().into()
    }
    async fn answer(&self, rid: &str, prior: Option<&str>) -> String {
        let body = json!({"requestId":rid,"baseRevision":1,"idempotencyKey":prior.unwrap_or(rid),
            "answer":{"kind":"response","text":"private answer","wrapUp":false}});
        let (action, input) = match prior {
            Some(event) => (
                "correct",
                json!({"supersedesEventId":event,"submission":body}),
            ),
            None => ("answer", body),
        };
        let r = self
            .post(&format!("/v1/requests/{rid}/{action}"), input)
            .await;
        r["event"]["eventId"].as_str().unwrap().into()
    }
    async fn explicit(&self, key: &str, mode: &str, t3_project: &str) -> Value {
        let link = meatbox_core::ThreadUrl::t3_route(&self.environment, THREAD).unwrap();
        self.post(
            "/v1/requests",
            json!({"project":"demo","conversationId":"explicit","mode":mode,
            "idempotencyKey":key,"presentation":{"question":"What?"},"t3ProjectId":t3_project,
            "interaction":{"kind":"response"},"evidence":{"attachments":[]},
            "returnRoute":{"ownerConsumerId":meatbox_harness::owner_for(&link),
            "verifiedConversationLink":link}}),
        )
        .await
    }
    async fn delegated(&self, extra: Value) -> (String, Value) {
        let publisher = self
            .post(
                "/v1/credentials",
                json!({"credentialKind":"publisher",
            "label":"test","allowAllProjects":true,"allowedOperations":["publish"]}),
            )
            .await;
        let token = publisher["token"].as_str().unwrap().to_owned();
        let link = meatbox_core::ThreadUrl::t3_route(LOCAL, THREAD).unwrap();
        let mut body = json!({"project":"demo","conversationId":"explicit","mode":"publish",
            "idempotencyKey":"cli","presentation":{"question":"What?"},
            "interaction":{"kind":"response"},"evidence":{"attachments":[]},
            "returnRoute":{"ownerConsumerId":meatbox_harness::owner_for(&link),
            "verifiedConversationLink":link}});
        for (key, value) in extra.as_object().unwrap() {
            body[key] = value.clone();
        }
        let request = self
            .authenticated(&token, "POST", "/v1/requests", body.to_string())
            .await;
        assert_eq!(request["published"], false, "{request}");
        (token, request)
    }
    async fn challenge(&self, request: &Value) -> Value {
        let rid = &request["requestId"];
        let setup = self
            .post(
                "/v1/t3/return-route/challenge",
                json!({"requestId":rid,"revision":1,"context":self.context()}),
            )
            .await;
        let mut args = self.binding(rid, &setup, false);
        args["context"] = self.context();
        self.post("/v1/t3/return-route", args).await
    }
    fn number(&self, query: &str) -> i64 {
        self.db.query_row(query, [], |r| r.get(0)).unwrap()
    }
    async fn resume(&self) {
        self.db
            .execute("UPDATE delivery_events SET next_retry_at=0", [])
            .unwrap();
        self.post(
            "/v1/projects",
            json!({"slug":format!("wake-{}",self.number("SELECT count(*) FROM projects"))}),
        )
        .await;
    }
    async fn event(&self, rid: &str, eid: &str) -> Value {
        self.rpc("get", json!({"requestId":rid,"eventId":eid}))
            .await["event"]
            .clone()
    }
    async fn ack(&self, eid: &str) {
        let ack = self.rpc("ack", json!({"eventId":eid})).await;
        assert_eq!(ack["delivery"], "acknowledged", "{ack}");
    }
}

#[tokio::test]
async fn migration_from_six_preserves_installations() {
    let dir = tempfile::tempdir().unwrap();
    drop(open(&dir).await);
    let db = Connection::open(dir.path().join("meatbox.sqlite3")).unwrap();
    db.execute_batch(
        "DROP TABLE publisher_grants;
        DROP TABLE t3_delivery_attempts; DROP TABLE t3_return_bindings;
        DROP TABLE t3_binding_challenges; DROP INDEX request_account; DROP INDEX event_account;
        ALTER TABLE requests DROP COLUMN t3_project_id;
        ALTER TABLE credentials DROP COLUMN workflow_environment_id;
        ALTER TABLE pair_requests DROP COLUMN approved_project_ids_json;
        ALTER TABLE pair_requests DROP COLUMN environment_id;
        ALTER TABLE pair_requests DROP COLUMN purpose;
        ALTER TABLE pending_bootstrap DROP COLUMN claim_expires_at;
        ALTER TABLE pending_bootstrap DROP COLUMN claim_public_key;
        DELETE FROM schema_migrations WHERE version>=7;
        INSERT INTO t3_installations SELECT account_id,'installation','env',credential_id,
        'now','now',NULL FROM credentials;",
    )
    .unwrap();
    drop(open(&dir).await);
    let state: (i64, String) = db
        .query_row(
            "SELECT max(version),installation_id FROM schema_migrations
        CROSS JOIN t3_installations",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!(state, (9, "installation".into()));
    assert_eq!(
        db.query_row("SELECT count(*) FROM pragma_foreign_key_check", [], |r| r
            .get::<_, i64>(
            0
        ))
        .unwrap(),
        0
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn challenge_is_scoped_single_use_and_atomic() {
    let f = Fixture::new(LOCAL).await;
    let args = f.staged(false).await;
    let original = f.peer.lock().unwrap().task.clone();
    for (key, value) in [
        ("scheduledTaskId", json!("edited")),
        ("prompt", json!("copied")),
        ("boundThreadId", json!("other")),
        ("projectId", json!("other")),
        ("enabled", json!(true)),
        ("nextRunAt", json!("tomorrow")),
        ("lastRunStatus", json!("succeeded")),
        (
            "schedule",
            json!({"type":"once","runAt":"2020-01-01T00:00:00Z"}),
        ),
    ] {
        let mut bad = original.clone();
        bad[key] = value;
        f.peer.lock().unwrap().task = bad;
        assert!(
            f.rpc("connect_return_route", args.clone()).await["code"].is_string(),
            "{key}"
        );
    }
    f.peer.lock().unwrap().task = original;
    f.peer.lock().unwrap().wrong_environment = true;
    assert_eq!(
        f.rpc("connect_return_route", args.clone()).await["code"],
        "t3_reconnect"
    );
    f.peer.lock().unwrap().wrong_environment = false;
    f.db.execute("UPDATE t3_binding_challenges SET expires_at=0", [])
        .unwrap();
    assert_eq!(
        f.rpc("connect_return_route", args.clone()).await["code"],
        "forbidden"
    );
    assert_eq!(
        f.number("SELECT count(*) FROM t3_binding_challenges WHERE consumed_at IS NOT NULL"),
        0
    );
    assert_eq!(f.number("SELECT published FROM active_requests"), 0);
    assert_eq!(f.number("SELECT count(*) FROM t3_return_bindings"), 0);
    let fresh = f.ask("first").await;
    let setup = &fresh["setup"]["outbound"];
    let mut next = args;
    next["nonce"] = setup["nonce"].clone();
    let task = &setup["schedule_task"];
    next["scheduledTaskId"] = json!(format!(
        "scheduled-task:command:mcp:namespace:schedule-task:{}",
        task["clientRequestId"].as_str().unwrap()
    ));
    {
        let mut peer = f.peer.lock().unwrap();
        for k in ["prompt", "schedule", "clientRequestId"] {
            peer.task[k] = task[k].clone();
        }
        peer.task["scheduledTaskId"] = next["scheduledTaskId"].clone();
    }
    let (a, b) = tokio::join!(
        f.rpc("connect_return_route", next.clone()),
        f.rpc("connect_return_route", next.clone())
    );
    assert_eq!(a["published"], true, "{a}");
    assert_eq!(b["published"], true, "{b}");
    assert_ne!(a["replayed"], b["replayed"]);
    wait(|| {
        f.number(
            "SELECT count(*) FROM t3_binding_challenges WHERE consumed_at IS NOT NULL
        AND cleanup_task_id IS NULL",
        ) == 1
    })
    .await;
    assert_eq!(f.number("SELECT count(*) FROM t3_return_bindings"), 1);
    assert_eq!(f.number("SELECT published FROM active_requests"), 1);
    assert_eq!(f.peer.lock().unwrap().deletes, 1);
    next["scheduledTaskId"] = json!("different");
    assert_eq!(
        f.rpc("connect_return_route", next).await["code"],
        "forbidden"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn cleanup_keeps_modified_tasks_and_retries_unreachable_deletes() {
    for edited in [true, false] {
        let f = Fixture::new(LOCAL).await;
        f.peer.lock().unwrap().edited = edited;
        f.peer.lock().unwrap().failed_delete = !edited;
        f.bind(false).await;
        let pending = "SELECT count(*) FROM t3_binding_challenges
            WHERE consumed_at IS NOT NULL AND cleanup_task_id IS NOT NULL";
        if edited {
            wait(|| f.number(pending) == 0).await;
            assert_eq!(f.peer.lock().unwrap().deletes, 0);
            continue;
        }
        wait(|| f.peer.lock().unwrap().deletes > 0).await;
        assert_eq!(f.number(pending), 1);
        f.peer.lock().unwrap().failed_delete = false;
        f.resume().await;
        wait(|| f.number(pending) == 0).await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn pending_and_uncertain_delivery_keep_the_same_wake() {
    let f = Fixture::new(LOCAL).await;
    let rid = f.bind(false).await;
    wait(|| f.peer.lock().unwrap().deletes == 1).await;
    f.peer.lock().unwrap().pending = 1;
    let eid = f.answer(&rid, None).await;
    wait(|| f.number("SELECT next_retry_at FROM delivery_events") > 0).await;
    assert_eq!(f.number("SELECT count(*) FROM t3_delivery_attempts"), 0);
    assert_eq!(f.number("SELECT attempt_count FROM delivery_events"), 0);
    {
        let mut peer = f.peer.lock().unwrap();
        assert!(peer.messages.is_empty());
        peer.pending = 0;
        peer.lost = true;
    }
    f.resume().await;
    wait(|| {
        f.number("SELECT count(*) FROM delivery_events WHERE lease_id IS NULL AND attempt_count=1")
            == 1
    })
    .await;
    f.peer.lock().unwrap().lost = false;
    f.resume().await;
    wait(|| f.number("SELECT count(*) FROM t3_delivery_attempts WHERE message_id='m'") == 1).await;
    let messages = f.peer.lock().unwrap().messages.clone();
    assert_eq!(messages.len(), 2);
    assert_eq!(messages[0], messages[1]);
    let event = f.event(&rid, &eid).await;
    assert_eq!(event["runId"], "r");
    assert_eq!(event["delivery"], "transportAccepted");
    assert_eq!(
        f.api("GET", &format!("/v1/events/{eid}"), Body::empty())
            .await["messageId"],
        "m"
    );
    f.ack(&eid).await;
    for file in std::fs::read_dir(f.dir.path())
        .unwrap()
        .flatten()
        .filter(|e| e.path().is_file())
    {
        assert!(!std::fs::read(file.path())
            .unwrap()
            .windows(BEARER.len())
            .any(|w| w == BEARER.as_bytes()));
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn uncertainty_never_crosses_an_oauth_namespace() {
    for env in [LOCAL, "linked"] {
        let f = Fixture::new(env).await;
        let rid = f.bind(false).await;
        f.peer.lock().unwrap().lost = true;
        let eid = f.answer(&rid, None).await;
        wait(|| {
            f.number(
                "SELECT count(*) FROM delivery_events WHERE lease_id IS NULL AND attempt_count=1",
            ) == 1
        })
        .await;
        if env == LOCAL {
            f.peer.lock().unwrap().generation += 1;
        }
        f.resume().await;
        wait(|| {
            f.number("SELECT count(*) FROM t3_delivery_attempts WHERE hold_reason IS NOT NULL") == 1
        })
        .await;
        assert_eq!(f.peer.lock().unwrap().messages.len(), 1);
        assert!(f.event(&rid, &eid).await["holdReason"]
            .as_str()
            .unwrap()
            .contains("uncertain"));
        f.ack(&eid).await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn in_flight_receipt_cannot_revive_ack_or_retirement() {
    for correct in [true, false] {
        let f = Fixture::new(LOCAL).await;
        let rid = f.bind(false).await;
        let pause = Arc::new(Notify::new());
        f.peer.lock().unwrap().pause = Some(pause.clone());
        let eid = f.answer(&rid, None).await;
        wait(|| !f.peer.lock().unwrap().messages.is_empty()).await;
        assert_eq!(
            f.number(
                "SELECT count(*) FROM t3_delivery_attempts
            WHERE first_possible_send_at IS NOT NULL"
            ),
            1
        );
        assert_eq!(
            f.post("/v1/events/pull", json!({"leaseSeconds":30})).await["events"],
            json!([])
        );
        if correct {
            f.answer(&rid, Some(&eid)).await;
        } else {
            f.ack(&eid).await;
        }
        pause.notify_one();
        if correct {
            wait(|| f.peer.lock().unwrap().messages.len() == 2).await;
        }
        let event = f.event(&rid, &eid).await;
        assert_eq!(
            event["delivery"],
            if correct { "retired" } else { "acknowledged" }
        );
        assert!(event["messageId"].is_null());
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn webhook_validates_configuration_and_never_sends_content() {
    let f = Fixture::new(LOCAL).await;
    let args = f.staged(true).await;
    let original = f.peer.lock().unwrap().task.clone();
    for (field, value) in [
        ("freshSession", json!(true)),
        ("sendMode", json!("steer")),
        ("blockedByPolicy", json!("restricted")),
        ("schedule", json!({"type":"webhook"})),
        ("boundThreadId", json!("other")),
        ("projectId", json!("other")),
    ] {
        f.peer.lock().unwrap().task[field] = value;
        assert!(f.rpc("connect_return_route", args.clone()).await["code"].is_string());
        f.peer.lock().unwrap().task = original.clone();
    }
    let mut wrong = args.clone();
    wrong["webhookUrl"] = json!("https://example.invalid/v1/hooks/0123456789abcdef/other/token");
    assert_eq!(
        f.rpc("connect_return_route", wrong).await["code"],
        "invalid_request"
    );
    let connected = f.rpc("connect_return_route", args).await;
    let rid = connected["requestId"].as_str().unwrap();
    let bytes = "private evidence";
    let file = json!({"digest":format!("sha256:{}",hex::encode(Sha256::digest(bytes))),
        "byteSize":bytes.len(),"filename":"private.txt","mediaType":"text/plain"});
    let plan = f
        .post(
            "/v1/uploads/init",
            json!({"project":"demo","operationKind":"replyAttachment","files":[file]}),
        )
        .await;
    f.api(
        "PUT",
        &format!(
            "/v1/uploads/{}",
            plan["uploads"][0]["uploadId"].as_str().unwrap()
        ),
        bytes,
    )
    .await;
    let result = f
        .post(
            &format!("/v1/requests/{rid}/answer"),
            json!({"requestId":rid,
        "baseRevision":1,"idempotencyKey":"answer","answer":{"kind":"response",
        "text":"private answer","wrapUp":false,"attachments":[file]}}),
        )
        .await;
    let eid = result["event"]["eventId"].as_str().unwrap();
    wait(|| !f.peer.lock().unwrap().hooks.is_empty()).await;
    let next = f.answer(rid, Some(eid)).await;
    wait(|| {
        f.peer
            .lock()
            .unwrap()
            .hooks
            .iter()
            .any(|h| h["eventId"] == next)
    })
    .await;
    f.db.execute(
        "UPDATE t3_delivery_attempts SET first_possible_send_at=unixepoch()-6*86400",
        [],
    )
    .unwrap();
    f.resume().await;
    wait(|| {
        f.number(
            "SELECT count(*) FROM t3_delivery_attempts WHERE hold_reason='replay_window_elapsed'",
        ) == 1
    })
    .await;
    f.ack(&next).await;
    let second = f.ask("second").await;
    assert_eq!(second["published"], true);
    let second_id = second["requestId"].as_str().unwrap();
    f.post(
        &format!("/v1/requests/{second_id}/clarifications"),
        json!({"baseRevision":1,"text":"private question"}),
    )
    .await;
    wait(|| {
        f.peer
            .lock()
            .unwrap()
            .hooks
            .iter()
            .any(|h| h["requestId"] == second_id)
    })
    .await;
    for body in &f.peer.lock().unwrap().hooks {
        assert_eq!(body.as_object().unwrap().len(), 4);
        assert_eq!(body["threadUrl"], "t3-thread://v2/local/origin");
        for key in ["account", "requestId", "eventId"] {
            assert!(body[key].is_string());
        }
        assert!(!body.to_string().contains("private"));
    }
    let cid = connected["conversationId"].as_str().unwrap();
    f.api(
        "PUT",
        &format!("/v1/conversations/{cid}/route"),
        json!({"transport":"webhook","webhookUrl":format!("{}/v1/hooks/new/other/token",f.origin)})
            .to_string(),
    )
    .await;
    assert_eq!(
        f.number("SELECT count(*) FROM t3_delivery_attempts WHERE hold_reason='route_changed'"),
        1
    );
    assert_eq!(f.number("SELECT count(*) FROM t3_return_bindings"), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn cli_authority_binds_an_explicit_conversation_and_replays_publication() {
    let f = Fixture::new(LOCAL).await;
    let link = meatbox_core::ThreadUrl::t3_route(LOCAL, THREAD).unwrap();
    let owner = meatbox_harness::owner_for(&link);
    let request = f
        .post(
            "/v1/requests",
            json!({"project":"demo","conversationId":"explicit",
        "mode":"staged","idempotencyKey":"cli","presentation":{"question":"What?"},
        "interaction":{"kind":"response"},"evidence":{"attachments":[]},
        "returnRoute":{"ownerConsumerId":owner,"verifiedConversationLink":link,
        "transport":"pollOnly"}}),
        )
        .await;
    let mut input = json!({"requestId":request["requestId"],"revision":1,"context":f.context()});
    let challenge = f.post("/v1/t3/return-route/challenge", input.clone()).await;
    let mut task = challenge["schedule_task"].clone();
    let key = task["clientRequestId"].as_str().unwrap();
    let id = format!("scheduled-task:command:mcp:provider:schedule-task:{key}");
    task["scheduledTaskId"] = json!(id);
    task["boundThreadId"] = json!(THREAD);
    task["projectId"] = json!(PROJECT);
    task["nextRunAt"] = Value::Null;
    task["lastRunStatus"] = json!("never");
    f.peer.lock().unwrap().task = task;
    input["nonce"] = challenge["nonce"].clone();
    input["scheduledTaskId"] = json!(id);
    let published = f.post("/v1/t3/return-route", input.clone()).await;
    assert_eq!(
        published["request"]["returnRoute"]["transport"],
        "outboundConsumer"
    );
    assert_eq!(published["conversationId"], "explicit");
    assert_eq!(f.post("/v1/t3/return-route", input).await["replayed"], true);
    let rid = request["requestId"].as_str().unwrap();
    let eid = f.answer(rid, None).await;
    wait(|| f.number("SELECT count(*) FROM t3_delivery_attempts WHERE message_id='m'") == 1).await;
    assert_eq!(
        f.api("GET", &format!("/v1/events/{eid}"), Body::empty())
            .await["runId"],
        "r"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn reconnect_before_first_send_and_pending_approval_racing_the_read() {
    let f = Fixture::new(LOCAL).await;
    let rid = f.bind(false).await;
    f.peer.lock().unwrap().missing = true;
    let eid = f.answer(&rid, None).await;
    wait(|| f.number("SELECT count(*) FROM delivery_events WHERE last_error='t3_reconnect'") == 1)
        .await;
    assert_eq!(f.number("SELECT count(*) FROM t3_delivery_attempts"), 0);
    {
        let mut peer = f.peer.lock().unwrap();
        peer.missing = false;
        peer.approval_after_read = true;
        peer.generation += 1;
    }
    f.resume().await;
    wait(|| f.number("SELECT count(*) FROM t3_delivery_attempts WHERE message_id='m'") == 1).await;
    assert_eq!(f.peer.lock().unwrap().pending, 1);
    assert_eq!(f.peer.lock().unwrap().messages.len(), 1);
    f.ack(&eid).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn changed_modes_and_mismatched_receipts_cannot_mark_acceptance() {
    for mode_change in [true, false] {
        let f = Fixture::new(LOCAL).await;
        let rid = f.bind(false).await;
        if mode_change {
            f.peer.lock().unwrap().mode = Some("full-access".into());
        } else {
            f.peer.lock().unwrap().bad_receipt = true;
        }
        let eid = f.answer(&rid, None).await;
        wait(|| f.number("SELECT count(*) FROM delivery_events WHERE next_retry_at>0") == 1).await;
        let event = f.event(&rid, &eid).await;
        assert_eq!(event["delivery"], "saved");
        assert!(event["messageId"].is_null());
        assert_eq!(
            f.peer.lock().unwrap().messages.len(),
            usize::from(!mode_change)
        );
        f.ack(&eid).await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn unverified_t3_never_uses_the_generic_projection() {
    let f = Fixture::new(LOCAL).await;
    let rid = f.bind(true).await;
    f.db.execute("DELETE FROM t3_return_bindings", []).unwrap();
    let eid = f.answer(&rid, None).await;
    wait(|| {
        f.number(
            "SELECT count(*) FROM delivery_events
        WHERE last_error='t3_setup_required'",
        ) == 1
    })
    .await;
    assert!(f.peer.lock().unwrap().hooks.is_empty());
    assert_eq!(f.number("SELECT count(*) FROM t3_delivery_attempts"), 0);
    assert_eq!(
        f.api("GET", &format!("/v1/events/{eid}"), Body::empty())
            .await["holdReason"],
        "t3_setup_required"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn owner_binds_both_transports_without_publishing_for_the_publisher() {
    for hook in [true, false] {
        let f = Fixture::new(LOCAL).await;
        let publisher = f
            .post(
                "/v1/credentials",
                json!({"credentialKind":"publisher",
            "label":"test","allowAllProjects":true,"allowedOperations":["publish"]}),
            )
            .await;
        let token = publisher["token"].as_str().unwrap();
        let link = meatbox_core::ThreadUrl::t3_route(LOCAL, THREAD).unwrap();
        let owner = meatbox_harness::owner_for(&link);
        let request = f
            .authenticated(
                token,
                "POST",
                "/v1/requests",
                json!({"project":"demo","conversationId":"explicit","mode":"publish",
                "idempotencyKey":"cli","presentation":{"question":"What?"},
                "interaction":{"kind":"response"},"evidence":{"attachments":[]},
                "returnRoute":{"ownerConsumerId":owner,"verifiedConversationLink":link}})
                .to_string(),
            )
            .await;
        assert_eq!(request["published"], false);
        let rid = request["requestId"].as_str().unwrap();
        let setup = if hook {
            let account = request["request"]["authority"]["recipientId"]
                .as_str()
                .unwrap();
            json!({"schedule_task":meatbox_harness::webhook_task(account, &link)})
        } else {
            f.post(
                "/v1/t3/return-route/challenge",
                json!({"requestId":rid,"revision":1,"context":f.context()}),
            )
            .await
        };
        let mut args = f.binding(&request["requestId"], &setup, hook);
        args["context"] = f.context();
        let bound = f.post("/v1/t3/return-route", args).await;
        assert_eq!(bound["published"], false);
        assert_eq!(
            bound["request"]["authority"]["publisherId"],
            publisher["credentialId"]
        );
        let published = f
            .authenticated(
                token,
                "POST",
                &format!("/v1/requests/{rid}/publish"),
                json!({"revision":1}).to_string(),
            )
            .await;
        assert_eq!(published["published"], true);
        let eid = f.answer(rid, None).await;
        wait(|| {
            let peer = f.peer.lock().unwrap();
            if hook {
                !peer.hooks.is_empty()
            } else {
                !peer.messages.is_empty()
            }
        })
        .await;
        let wake: Value = {
            let peer = f.peer.lock().unwrap();
            if hook {
                peer.hooks[0].clone()
            } else {
                let text = peer.messages[0]["message"].as_str().unwrap();
                serde_json::from_str(
                    text.strip_prefix(meatbox_harness::WAKE_INSTRUCTIONS)
                        .unwrap(),
                )
                .unwrap()
            }
        };
        assert_eq!(wake["requestId"], rid);
        assert_eq!(wake["eventId"], eid);
        let path = format!("/v1/events/{eid}");
        let fetched = f.authenticated(token, "GET", &path, Body::empty()).await;
        assert_eq!(
            fetched["payload"]["submission"]["answer"]["text"],
            "private answer"
        );
        let ack = f
            .authenticated(
                token,
                "POST",
                &format!("{path}/ack"),
                json!({"eventId":eid,"conversationId":"explicit","ownerConsumerId":owner})
                    .to_string(),
            )
            .await;
        assert_eq!(ack["delivery"], "acknowledged");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn safer_modes_preserve_the_bound_ceiling_and_escalation_holds() {
    for (before, limit, after, interaction, allowed) in [
        ("auto", "default", "approval-required", "default", true),
        ("auto", "default", "auto-accept-edits", "plan", true),
        ("auto", "default", "auto", "plan", true),
        ("approval-required", "default", "auto", "default", false),
        ("auto", "plan", "auto", "default", false),
        ("auto", "default", "unknown", "plan", false),
    ] {
        let f = Fixture::new(LOCAL).await;
        {
            let mut peer = f.peer.lock().unwrap();
            peer.mode = Some(before.into());
            peer.interaction = Some(limit.into());
            peer.ceiling = Some(format!("{before}/{limit}"));
        }
        let rid = f.bind(false).await;
        {
            let mut peer = f.peer.lock().unwrap();
            peer.mode = Some(after.into());
            peer.interaction = Some(interaction.into());
        }
        let eid = f.answer(&rid, None).await;
        wait(|| f.number("SELECT next_retry_at FROM delivery_events") > 0).await;
        let event = f.event(&rid, &eid).await;
        assert_eq!(event["delivery"] == "transportAccepted", allowed);
        assert_eq!(event["holdReason"].is_string(), !allowed);
        assert_eq!(f.peer.lock().unwrap().messages.len(), usize::from(allowed));
        f.ack(&eid).await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn grant_rotation_during_reads_only_holds_an_uncertain_send() {
    for previous in [false, true] {
        let f = Fixture::new(LOCAL).await;
        let rid = f.bind(false).await;
        {
            let mut peer = f.peer.lock().unwrap();
            peer.lost = previous;
            peer.rotate_on_read = !previous;
        }
        let eid = f.answer(&rid, None).await;
        wait(|| f.number("SELECT next_retry_at FROM delivery_events") > 0).await;
        assert_eq!(
            f.number("SELECT count(*) FROM t3_delivery_attempts"),
            i64::from(previous)
        );
        {
            let mut peer = f.peer.lock().unwrap();
            assert_eq!(peer.messages.len(), usize::from(previous));
            peer.lost = false;
            peer.rotate_on_read = previous;
        }
        f.resume().await;
        wait(|| f.number("SELECT next_retry_at FROM delivery_events") > 0).await;
        let event = f.event(&rid, &eid).await;
        if previous {
            assert_eq!(event["holdReason"], "grant_changed");
        } else {
            assert_eq!(event["delivery"], "transportAccepted");
            assert_eq!(
                f.number(
                    "SELECT count(*) FROM t3_delivery_attempts
                WHERE grant_generation LIKE '%000000000001' AND hold_reason IS NULL"
                ),
                1
            );
        }
        assert_eq!(f.peer.lock().unwrap().messages.len(), 1);
        assert_eq!(f.peer.lock().unwrap().reads, 3);
        f.ack(&eid).await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn linked_preliminary_calls_renew_the_lease_and_each_get_a_request_deadline() {
    let f = Fixture::new("linked").await;
    let rid = f.bind(false).await;
    f.peer.lock().unwrap().delay = Duration::from_millis(5200);
    let start = std::time::Instant::now();
    let eid = f.answer(&rid, None).await;
    tokio::time::timeout(Duration::from_secs(45), async {
        while f.number("SELECT next_retry_at FROM delivery_events") == 0 {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .unwrap();
    assert!(start.elapsed() > Duration::from_secs(30));
    assert_eq!(f.event(&rid, &eid).await["delivery"], "transportAccepted");
    assert_eq!(f.peer.lock().unwrap().messages.len(), 1);
    f.ack(&eid).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn cli_and_mcp_bind_the_same_thread_without_contention() {
    let f = Fixture::new(LOCAL).await;
    let link = meatbox_core::ThreadUrl::t3_route(LOCAL, THREAD).unwrap();
    let owner = meatbox_harness::owner_for(&link);
    let cli = f
        .post(
            "/v1/requests",
            json!({"project":"demo","conversationId":owner.as_str(),"mode":"publish",
            "idempotencyKey":"cli","presentation":{"question":"What?"},
            "interaction":{"kind":"response"},"evidence":{"attachments":[]},
            "returnRoute":{"ownerConsumerId":owner,"verifiedConversationLink":link}}),
        )
        .await;
    assert_eq!(cli["published"], false);
    assert_eq!(f.challenge(&cli).await["published"], true);
    let args = f.staged(true).await;
    let mcp = f.rpc("connect_return_route", args).await;
    assert_eq!(mcp["published"], true, "{mcp}");
    let conversation = mcp["conversationId"].as_str().unwrap();
    assert!(conversation.starts_with("t3-mcp-"));
    assert_ne!(conversation, owner.as_str());
    let rid = mcp["requestId"].as_str().unwrap();
    let eid = f.answer(rid, None).await;
    wait(|| {
        f.peer
            .lock()
            .unwrap()
            .hooks
            .iter()
            .any(|h| h["eventId"] == eid)
    })
    .await;
    let hook = f.peer.lock().unwrap().hooks[0].clone();
    assert_eq!(hook.as_object().unwrap().len(), 4);
    assert_eq!(hook["threadUrl"], link);
    f.ack(&eid).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn verifying_the_same_webhook_releases_waiting_wakes() {
    let f = Fixture::new(LOCAL).await;
    let rid = f.bind(true).await;
    f.db.execute("DELETE FROM t3_return_bindings", []).unwrap();
    let eid = f.answer(&rid, None).await;
    wait(|| {
        f.number("SELECT count(*) FROM delivery_events WHERE last_error='t3_setup_required'") == 1
    })
    .await;
    let second = f.ask("second").await;
    assert_eq!(second["state"], "staged", "{second}");
    let version = f.number("SELECT route_version FROM conversation_routes");
    let args = f.binding(&second["requestId"], &second["setup"], true);
    let bound = f.rpc("connect_return_route", args).await;
    assert_eq!(bound["routeRevision"], version, "{bound}");
    wait(|| {
        f.peer
            .lock()
            .unwrap()
            .hooks
            .iter()
            .any(|h| h["eventId"] == eid)
    })
    .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn publish_keeps_the_originating_t3_project() {
    let f = Fixture::new(LOCAL).await;
    f.db.execute(
        "INSERT INTO t3_installation_projects SELECT account_id,installation_id,'other',
        project_id FROM t3_installation_projects",
        [],
    )
    .unwrap();
    let first = f.explicit("first", "publish", PROJECT).await;
    assert_eq!(f.challenge(&first).await["published"], true);
    let other = f.explicit("other", "publish", "other").await;
    assert_eq!(other["published"], false, "{other}");
    let rid = other["requestId"].as_str().unwrap();
    let (status, refused) = f
        .send(
            &f.owner,
            "POST",
            &format!("/v1/requests/{rid}/publish"),
            json!({"revision":1}).to_string(),
        )
        .await;
    assert_eq!(status, StatusCode::CONFLICT, "{refused}");
    assert_eq!(refused["code"], "t3_setup_required");
}

#[tokio::test(flavor = "multi_thread")]
async fn webhook_retries_after_success_only_with_observed_dedupe() {
    for observed in [true, false] {
        let f = Fixture::new(LOCAL).await;
        f.peer.lock().unwrap().missing = !observed;
        let rid = f.bind(true).await;
        assert_eq!(
            f.number("SELECT dedupe_verified FROM t3_return_bindings"),
            i64::from(observed)
        );
        let eid = f.answer(&rid, None).await;
        wait(|| f.peer.lock().unwrap().hooks.len() == 1).await;
        f.resume().await;
        if observed {
            wait(|| f.peer.lock().unwrap().hooks.len() == 2).await;
        } else {
            tokio::time::sleep(Duration::from_millis(500)).await;
            assert_eq!(f.peer.lock().unwrap().hooks.len(), 1);
        }
        f.ack(&eid).await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn locked_credentials_defer_an_uncertain_send_until_the_same_grant_returns() {
    let f = Fixture::new(LOCAL).await;
    let rid = f.bind(false).await;
    f.peer.lock().unwrap().lost = true;
    let eid = f.answer(&rid, None).await;
    wait(|| {
        f.number("SELECT count(*) FROM delivery_events WHERE lease_id IS NULL AND attempt_count=1")
            == 1
    })
    .await;
    {
        let mut peer = f.peer.lock().unwrap();
        peer.lost = false;
        peer.locked = true;
    }
    f.resume().await;
    wait(|| f.number("SELECT next_retry_at FROM delivery_events") > 0).await;
    assert_eq!(
        f.number("SELECT count(*) FROM t3_delivery_attempts WHERE hold_reason IS NOT NULL"),
        0
    );
    f.peer.lock().unwrap().locked = false;
    f.resume().await;
    wait(|| f.number("SELECT count(*) FROM t3_delivery_attempts WHERE message_id='m'") == 1).await;
    let messages = f.peer.lock().unwrap().messages.clone();
    assert_eq!(messages.len(), 2);
    assert_eq!(messages[0], messages[1]);
    f.ack(&eid).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn rebinding_an_outbound_thread_records_the_new_mode_ceiling() {
    let f = Fixture::new(LOCAL).await;
    let first = f.explicit("first", "publish", PROJECT).await;
    assert_eq!(f.challenge(&first).await["published"], true);
    let second = f.explicit("second", "staged", PROJECT).await;
    f.peer.lock().unwrap().mode = Some("approval-required".into());
    let rebound = f.challenge(&second).await;
    assert_eq!(rebound["published"], true, "{rebound}");
    assert_eq!(
        f.number("SELECT count(*) FROM t3_return_bindings WHERE runtime_mode='approval-required'"),
        1
    );
    assert_eq!(f.number("SELECT count(*) FROM t3_return_bindings"), 2);
}

#[tokio::test(flavor = "multi_thread")]
async fn staged_replays_report_live_publication_and_readiness() {
    let f = Fixture::new(LOCAL).await;
    let pending = f.explicit("pending", "publish", PROJECT).await;
    assert_eq!(pending["routeReady"], false, "{pending}");
    let first = f.explicit("first", "publish", PROJECT).await;
    assert_eq!(f.challenge(&first).await["published"], true);
    let ready = f.explicit("pending", "publish", PROJECT).await;
    assert_eq!(ready["replayed"], true);
    assert_eq!(ready["state"], "staged");
    assert_eq!(ready["routeReady"], true, "{ready}");
    f.db.execute("DELETE FROM t3_return_bindings", []).unwrap();
    let lost = f.explicit("pending", "publish", PROJECT).await;
    assert_eq!(lost["routeReady"], false, "{lost}");
    let rid = pending["requestId"].as_str().unwrap();
    f.post(
        &format!("/v1/requests/{rid}/cancel"),
        json!({"requestId":rid,"baseRevision":1,"reason":"obsolete"}),
    )
    .await;
    let cancelled = f.explicit("pending", "publish", PROJECT).await;
    assert_eq!(cancelled["state"], "cancelled");
    assert_eq!(cancelled["published"], false, "{cancelled}");
}

#[tokio::test(flavor = "multi_thread")]
async fn owner_repairs_and_rebinds_the_same_staged_request() {
    let f = Fixture::new(LOCAL).await;
    let (token, request) = f.delegated(json!({})).await;
    let rid = request["requestId"].as_str().unwrap();
    for revision in [1, 1, 2] {
        if revision == 2 {
            let path = format!("/v1/requests/{rid}");
            let mut next =
                f.authenticated(&token, "GET", &path, Body::empty()).await["request"].clone();
            next["revision"]["revision"] = json!(2);
            next["revision"]["changeSummary"] = json!("Reworded");
            let typed: meatbox_core::DecisionRequest =
                serde_json::from_value(next.clone()).unwrap();
            next["revision"]["contentDigest"] =
                json!(meatbox_core::canonical_content_digest(&typed).unwrap());
            let body = json!({"requestId":rid,"baseRevision":1,"replacement":next});
            f.authenticated(
                &token,
                "POST",
                &format!("{path}/revisions"),
                body.to_string(),
            )
            .await;
        }
        let setup = f
            .post(
                "/v1/t3/return-route/challenge",
                json!({"requestId":rid,"revision":revision,"context":f.context()}),
            )
            .await;
        let mut args = f.binding(&request["requestId"], &setup, false);
        args["revision"] = json!(revision);
        args["context"] = f.context();
        let bound = f.post("/v1/t3/return-route", args.clone()).await;
        assert_eq!(bound["state"], "staged", "{bound}");
        assert_eq!(f.post("/v1/t3/return-route", args).await["replayed"], true);
        assert_eq!(f.number("SELECT count(*) FROM t3_return_bindings"), 1);
        f.db.execute("DELETE FROM t3_return_bindings", []).unwrap();
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn owner_binding_rejects_an_expired_staged_draft() {
    let f = Fixture::new(LOCAL).await;
    let expires = time::OffsetDateTime::now_utc() + time::Duration::seconds(2);
    let at = expires
        .format(&time::format_description::well_known::Rfc3339)
        .unwrap();
    let (_, request) = f.delegated(json!({"mode":"staged","expiresAt":at})).await;
    let rid = &request["requestId"];
    let setup = f
        .post(
            "/v1/t3/return-route/challenge",
            json!({"requestId":rid,"revision":1,"context":f.context()}),
        )
        .await;
    let mut args = f.binding(rid, &setup, false);
    args["context"] = f.context();
    let version = f.number("SELECT route_version FROM conversation_routes");
    tokio::time::sleep(Duration::from_millis(2500)).await;
    let (status, refused) = f
        .send(&f.owner, "POST", "/v1/t3/return-route", args.to_string())
        .await;
    assert_eq!(status, StatusCode::CONFLICT, "{refused}");
    assert_eq!(refused["code"], "expired");
    assert_eq!(
        f.number("SELECT route_version FROM conversation_routes"),
        version
    );
    assert_eq!(f.number("SELECT count(*) FROM t3_return_bindings"), 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn staged_requests_publish_on_an_existing_binding_without_a_route_change() {
    let f = Fixture::new(LOCAL).await;
    let args = f.staged(false).await;
    let second = f.ask("second").await;
    assert_eq!(second["state"], "staged", "{second}");
    let rid = f.rpc("connect_return_route", args).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    f.peer.lock().unwrap().lost = true;
    f.answer(&rid, None).await;
    wait(|| {
        f.number("SELECT count(*) FROM delivery_events WHERE lease_id IS NULL AND attempt_count=1")
            == 1
    })
    .await;
    let route = "SELECT route_version FROM conversation_routes";
    let version = f.number(route);
    let challenges = f.number("SELECT count(*) FROM t3_binding_challenges");
    let replayed = f.ask("second").await;
    assert_eq!(replayed["published"], true, "{replayed}");
    assert_eq!(replayed["state"], "open");
    assert_eq!(f.number(route), version);
    assert_eq!(
        f.number("SELECT count(*) FROM t3_binding_challenges"),
        challenges
    );
    assert_eq!(
        f.number("SELECT count(*) FROM t3_delivery_attempts WHERE hold_reason='route_changed'"),
        0
    );

    let first = f.explicit("first", "publish", PROJECT).await;
    assert_eq!(f.challenge(&first).await["published"], true);
    let task = f.peer.lock().unwrap().task["scheduledTaskId"].clone();
    let staged = f.explicit("staged", "staged", PROJECT).await;
    let explicit = "SELECT route_version FROM conversation_routes WHERE conversation_id='explicit'";
    let version = f.number(explicit);
    let published = f
        .post(
            "/v1/t3/return-route",
            json!({"requestId":staged["requestId"],"revision":1,"scheduledTaskId":task,
            "context":f.context()}),
        )
        .await;
    assert_eq!(published["published"], true, "{published}");
    assert_eq!(published["routeRevision"], version);
    assert_eq!(f.number(explicit), version);
}

#[tokio::test(flavor = "multi_thread")]
async fn binding_without_a_t3_project_requires_a_unique_mapping() {
    let f = Fixture::new(LOCAL).await;
    let context = json!({"environmentId":LOCAL,"threadId":THREAD});
    let link = meatbox_core::ThreadUrl::t3_route(LOCAL, THREAD).unwrap();
    let stage = |key: &str| {
        json!({"project":"demo","conversationId":"explicit","mode":"staged",
            "idempotencyKey":key,"presentation":{"question":"What?"},
            "interaction":{"kind":"response"},"evidence":{"attachments":[]},
            "returnRoute":{"ownerConsumerId":meatbox_harness::owner_for(&link),
            "verifiedConversationLink":link}})
    };
    let request = f.post("/v1/requests", stage("unique")).await;
    let rid = &request["requestId"];
    let setup = f
        .post(
            "/v1/t3/return-route/challenge",
            json!({"requestId":rid,"revision":1,"context":context}),
        )
        .await;
    let mut args = f.binding(rid, &setup, false);
    args["context"] = context.clone();
    let bound = f.post("/v1/t3/return-route", args).await;
    assert_eq!(bound["published"], true, "{bound}");
    assert_eq!(
        f.number("SELECT count(*) FROM t3_return_bindings WHERE t3_project_id='project'"),
        1
    );
    f.db.execute(
        "INSERT INTO t3_installation_projects SELECT account_id,installation_id,'other',
        project_id FROM t3_installation_projects",
        [],
    )
    .unwrap();
    let ambiguous = f.post("/v1/requests", stage("ambiguous")).await;
    let (status, refused) = f
        .send(
            &f.owner,
            "POST",
            "/v1/t3/return-route/challenge",
            json!({"requestId":ambiguous["requestId"],"revision":1,"context":context}).to_string(),
        )
        .await;
    assert_eq!(status, StatusCode::FORBIDDEN, "{refused}");
}

#[tokio::test(flavor = "multi_thread")]
async fn restoring_a_project_mapping_releases_a_setup_hold() {
    let f = Fixture::new(LOCAL).await;
    let first = f.explicit("first", "publish", PROJECT).await;
    let account = first["request"]["authority"]["recipientId"]
        .as_str()
        .unwrap();
    let link = meatbox_core::ThreadUrl::t3_route(LOCAL, THREAD).unwrap();
    let setup = json!({"schedule_task":meatbox_harness::webhook_task(account, &link)});
    let mut args = f.binding(&first["requestId"], &setup, true);
    args["context"] = f.context();
    assert_eq!(f.post("/v1/t3/return-route", args).await["published"], true);
    let (installation, project): (String, String) =
        f.db.query_row(
            "SELECT installation_id,project_id FROM t3_installation_projects",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    let path = format!("/v1/t3/installations/{installation}");
    let scope = |projects: Value| json!({"environmentId":LOCAL,"projects":projects}).to_string();
    f.api("PUT", &path, scope(json!({}))).await;
    let rid = first["requestId"].as_str().unwrap();
    let eid = f.answer(rid, None).await;
    wait(|| {
        f.number("SELECT count(*) FROM delivery_events WHERE last_error='t3_setup_required'") == 1
    })
    .await;
    assert!(f.peer.lock().unwrap().hooks.is_empty());
    f.api("PUT", &path, scope(json!({(PROJECT):project}))).await;
    wait(|| {
        f.peer
            .lock()
            .unwrap()
            .hooks
            .iter()
            .any(|h| h["eventId"] == eid)
    })
    .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn an_offline_environment_does_not_block_cleanup_elsewhere() {
    let f = Fixture::new(LOCAL).await;
    f.post(
        "/v1/t3/installations",
        json!({"environmentId":"offline","projects":{}}),
    )
    .await;
    let args = f.staged(false).await;
    f.db.execute(
        "INSERT INTO t3_binding_challenges SELECT c.account_id,'0',i.installation_id,
        c.credential_id,c.t3_project_id,c.conversation_id,c.request_id,c.revision,
        c.expected_route_version,c.expires_at,1,'offline','fingerprint'
        FROM t3_binding_challenges c JOIN t3_installations i ON i.environment_id='offline'",
        [],
    )
    .unwrap();
    assert_eq!(f.rpc("connect_return_route", args).await["published"], true);
    wait(|| f.peer.lock().unwrap().deletes == 1).await;
    wait(|| {
        f.number("SELECT count(*) FROM t3_binding_challenges WHERE cleanup_task_id IS NOT NULL")
            == 1
    })
    .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn live_reverification_replaces_the_declared_task_snapshot() {
    let f = Fixture::new(LOCAL).await;
    f.peer.lock().unwrap().missing = true;
    f.bind(true).await;
    let observed = "SELECT count(*) FROM t3_scheduled_tasks WHERE expected_json LIKE '%signature%'";
    assert_eq!(f.number(observed), 0);
    f.db.execute("DELETE FROM t3_return_bindings", []).unwrap();
    f.peer.lock().unwrap().missing = false;
    let second = f.ask("second").await;
    assert_eq!(second["state"], "staged", "{second}");
    let args = f.binding(&second["requestId"], &second["setup"], true);
    assert_eq!(f.rpc("connect_return_route", args).await["published"], true);
    assert_eq!(f.number(observed), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn mcp_authoring_contract() {
    let f = Fixture::new(LOCAL).await;
    let list = f
        .post(
            "/mcp",
            json!({"jsonrpc":"2.0","id":1,"method":"tools/list"}),
        )
        .await;
    let schema = |name: &str| {
        &list["result"]["tools"]
            .as_array()
            .unwrap()
            .iter()
            .find(|t| t["name"] == name)
            .unwrap()["inputSchema"]
    };
    for name in ["ask", "check", "revise"] {
        let tool = schema(name);
        let manifest = &tool["properties"]["manifest"];
        for object in [tool, &tool["properties"]["context"], manifest] {
            assert_eq!(object["additionalProperties"], false);
            assert!(object["required"].is_array());
        }
        assert_eq!(
            manifest["required"]
                .as_array()
                .unwrap()
                .contains(&json!("changeSummary")),
            name == "revise"
        );
        let fields = &manifest["properties"];
        let attachment = &fields["evidence"]["properties"]["attachments"]["items"]["properties"];
        assert!(attachment.get("path").is_none());
        assert_eq!(
            attachment["webBrief"]["properties"]["minimumWidthPt"]["type"],
            "integer"
        );
        let interaction = &fields["interaction"]["properties"];
        assert_eq!(
            interaction["choices"]["items"]["properties"]["requiresFullCoverage"]["type"],
            "boolean"
        );
        assert_eq!(
            interaction["comparisonManifest"]["properties"]["pairs"]["type"],
            "array"
        );
        assert_eq!(
            fields["presentation"]["properties"]["lead"]["type"],
            "string"
        );
    }
    assert_eq!(schema("revise")["properties"]["baseRevision"]["minimum"], 1);
    let mut input = json!({"manifest":{"presentation":{"question":"What should change?","lead":""},
        "interaction":{"kind":"response"},"evidence":{"declaredItemCount":0,"attachments":[]}}});
    assert_eq!(f.rpc("check", input.clone()).await["warnings"], json!([]));
    for extra in [json!({"workflow":{}}), json!({"changeSummary":"Update"})] {
        let mut args = input.clone();
        args["context"] = f.context();
        args["manifest"]
            .as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        let error = f
            .post(
                "/mcp",
                json!({"jsonrpc":"2.0","id":1,"method":"tools/call",
            "params":{"name":"check","arguments":args}}),
            )
            .await;
        assert_eq!(error["error"]["code"], -32602);
    }
    input["manifest"]["interaction"] = json!({"kind":"buildCheck","requiredBuild":"1",
        "checks":[{"id":"axis","label":"Labels stay visible"}]});
    input["manifest"]["evidence"]["declaredItemCount"] = json!(1);
    assert_eq!(f.rpc("check", input.clone()).await["pass"], true);
    for invalid in [
        json!({"contentText":"x","contentBase64":"eA=="}),
        json!({"contentText":"x","availability":{"kind":"missing","reason":"offline"}}),
        json!({"path":"local.png","contentText":"bytes"}),
    ] {
        let mut item = json!({"id":"a","mediaType":"text/plain","blindSafe":false,
            "accessibleDescription":"Axis labels remain visible."});
        item.as_object_mut()
            .unwrap()
            .extend(invalid.as_object().unwrap().clone());
        input["manifest"]["evidence"]["attachments"] = json!([item]);
        assert_eq!(f.rpc("check", input.clone()).await["pass"], false);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn mcp_authoring_revisions_and_replay() {
    let f = Fixture::new(LOCAL).await;
    let manifest = json!({"presentation":{"question":"Ship?"},
        "evidence":{"attachments":[{"id":"report","label":"brief-dead.html",
            "accessibleDescription":"Attachment","mediaType":"text/html","blindSafe":false,
            "webBrief":{"desktopPreferred":false,"allowedFocusIds":[]},
            "contentText":"<h1>Weekly results</h1>"}]},
        "interaction":{"kind":"choice","allowCustomResponse":false,"optionalScopes":[],
            "choices":[{"id":"yes","label":"Yes","effect":" ","attachmentIds":[]},
            {"id":"no","label":"No","effect":"No","attachmentIds":[]}]},
        "expiresAt":"2099-01-01T00:00:00Z"});
    let checked = f.rpc("check", json!({"manifest":manifest})).await;
    assert_eq!(checked["pass"], true, "{checked}");
    assert_eq!(checked["warnings"].as_array().unwrap().len(), 5);
    for table in ["requests", "blobs", "staged_uploads", "idempotency_keys"] {
        assert_eq!(f.number(&format!("SELECT count(*) FROM {table}")), 0);
    }
    let args = json!({"manifest":manifest,"idempotencyKey":"report"});
    let ask = f.rpc("ask", args.clone()).await;
    assert_eq!(ask["warnings"], checked["warnings"], "{ask}");
    assert_eq!(ask["state"], "staged");
    let rid = &ask["requestId"];
    let mut update = json!({"requestId":rid,"baseRevision":1,"manifest":manifest});
    update["manifest"]
        .as_object_mut()
        .unwrap()
        .remove("expiresAt");
    update["manifest"]["changeSummary"] = json!("Include weekend totals.");
    update["manifest"]["invalidatedIds"] = json!(["weekdays"]);
    update["manifest"]["evidence"]["attachments"][0]["contentText"] = json!("<p>Seven days</p>");
    let mut foreign = update.clone();
    foreign["context"] = f.context();
    foreign["context"]["threadId"] = json!("other");
    let denied = f
        .post(
            "/mcp",
            json!({"jsonrpc":"2.0","id":1,"method":"tools/call",
        "params":{"name":"revise","arguments":foreign}}),
        )
        .await;
    assert_eq!(denied["result"]["structuredContent"]["code"], "forbidden");
    let mut wrong = update.clone();
    f.post("/v1/projects", json!({"slug":"elsewhere"})).await;
    wrong["project"] = json!("demo");
    wrong["manifest"]["project"] = json!("elsewhere");
    assert_eq!(f.rpc("revise", wrong).await["code"], "project_mismatch");
    for (key, value) in [
        ("schemaVersion", json!(2)),
        ("contentDigest", json!(format!("sha256:{}", "0".repeat(64)))),
    ] {
        let mut invalid = update.clone();
        invalid["manifest"][key] = value;
        assert_eq!(f.rpc("revise", invalid).await["code"], "validation_failed");
    }
    let (a, b) = tokio::join!(
        f.rpc("revise", update.clone()),
        f.rpc("revise", update.clone())
    );
    let (revision, stale) = if a["revision"] == 2 { (a, b) } else { (b, a) };
    assert_eq!(stale["code"], "stale_revision", "{stale} {revision}");
    assert_eq!(revision["warnings"], checked["warnings"]);
    assert_eq!(revision["state"], "staged");
    assert!(revision["request"]["revision"].get("expiresAt").is_none());
    assert_ne!(
        revision["setup"]["outbound"]["nonce"],
        ask["setup"]["outbound"]["nonce"]
    );
    assert_eq!(
        f.number("SELECT count(*) FROM t3_binding_challenges WHERE revision=2"),
        1
    );
    assert_eq!(
        f.number("SELECT count(*) FROM request_revision_blobs WHERE revision=2"),
        1
    );
    assert_eq!(
        revision["request"]["presentation"]["threadUrl"],
        ask["request"]["presentation"]["threadUrl"]
    );
    let explicit = json!("https://example.com/threads/42");
    let mut pinned = args.clone();
    pinned["idempotencyKey"] = json!("pinned");
    pinned["manifest"]["presentation"]["threadUrl"] = explicit.clone();
    let pinned = f.rpc("ask", pinned).await;
    assert_eq!(pinned["request"]["presentation"]["threadUrl"], explicit);
    let mut repinned = update.clone();
    repinned["requestId"] = pinned["requestId"].clone();
    repinned["manifest"]["presentation"]["threadUrl"] = explicit.clone();
    let repinned = f.rpc("revise", repinned).await;
    assert_eq!(repinned["request"]["presentation"]["threadUrl"], explicit);
    f.bind(false).await;
    let published = f.rpc("ask", args).await;
    assert_eq!(published["revision"], 2, "{published}");
    assert_eq!(published["state"], "open");
    assert_eq!(published["warnings"], checked["warnings"]);
    assert_eq!(
        f.number("SELECT count(*) FROM idempotency_keys WHERE result_json LIKE '%warnings%'"),
        0
    );
    let clarification = f
        .post(
            &format!("/v1/requests/{}/clarifications", rid.as_str().unwrap()),
            json!({"requestId":rid,"baseRevision":2,"text":"Which dates?"}),
        )
        .await;
    update["baseRevision"] = json!(2);
    update["manifest"]
        .as_object_mut()
        .unwrap()
        .remove("invalidatedIds");
    update["manifest"]["changeSummary"] = json!("Use Monday through Sunday.");
    assert_eq!(
        f.rpc("revise", update.clone()).await["code"],
        "reply_required"
    );
    update["replyToEventId"] = json!("unrelated");
    assert!(f.rpc("revise", update.clone()).await["code"].is_string());
    update["replyToEventId"] = clarification["event"]["eventId"].clone();
    let mut unauthorized = update.clone();
    let attachment = &mut unauthorized["manifest"]["evidence"]["attachments"][0];
    attachment.as_object_mut().unwrap().remove("contentText");
    attachment["availability"] = json!({"kind":"present","byteSize":1,
        "digest":format!("sha256:{}","f".repeat(64))});
    assert_eq!(f.rpc("revise", unauthorized).await["code"], "missing_blob");
    assert_eq!(
        f.number("SELECT count(*) FROM clarifications WHERE reply_json IS NOT NULL"),
        0
    );
    let replied = f.rpc("revise", update.clone()).await;
    assert_eq!(replied["state"], "open", "{replied}");
    assert!(replied["request"]["revision"]
        .get("invalidatedIds")
        .is_none());
    assert_eq!(
        replied["request"]["clarifications"][0]["reply"]["text"],
        update["manifest"]["changeSummary"]
    );
    update["baseRevision"] = json!(3);
    assert_eq!(f.rpc("revise", update).await["code"], "invalid_request");
}

#[tokio::test(flavor = "multi_thread")]
async fn mcp_revision_requires_binding_and_permission_confirmation() {
    let f = Fixture::new(LOCAL).await;
    let artifact = f
        .rpc(
            "ask",
            json!({"idempotencyKey":"artifact","manifest":{
        "interaction":{"kind":"artifact","whatChanged":"Added a print preview."},
        "presentation":{"question":"Proof preview"},"evidence":{"attachments":[]}}}),
        )
        .await;
    assert_eq!(artifact["state"], "reference", "{artifact}");
    let mut update = json!({"requestId":artifact["requestId"],"baseRevision":1,
        "manifest":{"presentation":{"question":"How many proofs?"},
            "interaction":{"kind":"response"},"evidence":{"attachments":[]},
            "changeSummary":"Ask for the print quantity."}});
    assert_eq!(
        f.rpc("revise", update.clone()).await["code"],
        "t3_setup_required"
    );
    f.bind(false).await;
    let permission: Value = serde_json::from_str(include_str!(
        "../../../skills/meatbox/references/examples/permission.json"
    ))
    .unwrap();
    update["manifest"]["interaction"] = permission["interaction"].clone();
    update["manifest"]["expiresAt"] = json!("2099-01-01T00:00:00Z");
    update["manifest"]["presentation"] = permission["presentation"].clone();
    update["manifest"]["changeSummary"] = json!("Request two proof sheets.");
    assert_eq!(
        f.rpc("revise", update.clone()).await["code"],
        "invalid_request"
    );
    update["manifest"]["explicitProjectConfirmed"] = json!(true);
    assert_eq!(
        f.rpc("revise", update.clone()).await["code"],
        "project_required"
    );
    update["project"] = json!("demo");
    let grant = f.rpc("revise", update.clone()).await;
    assert_eq!(grant["revision"], 2, "{grant}");
    assert_eq!(grant["warnings"], json!([]));
    update["baseRevision"] = json!(2);
    update["manifest"] = json!({"presentation":{"question":"Which sheet needs work?"},
        "interaction":{"kind":"response"},"evidence":{"attachments":[]},
        "changeSummary":"Ask for feedback instead."});
    let advisory = f.rpc("revise", update).await;
    assert_eq!(
        advisory["request"]["authority"]["explicitProjectConfirmed"],
        true
    );
}
