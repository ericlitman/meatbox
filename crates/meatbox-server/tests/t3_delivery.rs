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
    collections::HashSet,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::{net::TcpListener, sync::Notify};
use tower::ServiceExt;

const BEARER: &str = "synthetic-delivery-grant";
const PROJECT: &str = "project";
const SIBLING: &str = "sibling";
const THREAD: &str = "origin";
const LOCAL: &str = "local";

#[derive(Default)]
struct Peer {
    task: Value,
    home: Option<String>,
    archived: bool,
    edited: bool,
    failed_delete: bool,
    deletes: usize,
    pending: u32,
    approval_after_read: bool,
    missing: bool,
    bad_receipt: bool,
    reads: usize,
    messages: Vec<Value>,
    launches: Vec<Value>,
    no_provider: bool,
    expired: bool,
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
                    let known = task["scheduledTaskId"] == args["scheduledTaskId"];
                    json!({"tasks":if known{json!([task])}else{json!([])}})
                }
                "delete_scheduled_task" => {
                    peer.deletes += 1;
                    if peer.failed_delete {
                        return StatusCode::SERVICE_UNAVAILABLE.into_response();
                    }
                    json!({"scheduledTaskId":args["scheduledTaskId"],"deleted":true})
                }
                "orchestrator_capabilities" => {
                    let mut result = json!({"runtimeMode":"auto","interactionMode":"default"});
                    if !peer.no_provider {
                        result["providers"] = json!([
                            {"providerInstanceId":"disabled","driverKind":"claudeAgent",
                            "enabled":false,"canRunChildTask":true,"models":[{"id":"claude-x"}]},
                            {"providerInstanceId":"limited","driverKind":"claudeAgent",
                            "constraints":["disabled"],"canRunChildTask":true,
                            "models":[{"id":"claude-x"}]},
                            {"providerInstanceId":"primary","driverKind":"codex","constraints":[],
                            "canRunChildTask":true,"models":[{"id":"muse-x"},{"id":"gpt-test"}]}
                        ]);
                    }
                    result
                }
                "t3_thread_launch" => {
                    peer.launches.push(args.clone());
                    pause = peer.pause.take();
                    let id = if peer.bad_receipt { ".." } else { "new:thread" };
                    json!({"thread":{"threadId":id,"environmentId":args["environmentId"],
                        "projectId":args["projectId"].as_str().unwrap_or("scratch")}})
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
                    json!({"thread":{"projectId":peer.home.as_deref().unwrap_or(PROJECT),
                        "threadId":THREAD,
                        "runtimeMode":peer.mode.as_deref().unwrap_or("auto"),
                        "interactionMode":peer.interaction.as_deref().unwrap_or("plan"),
                        "pendingRequestCount":pending,"archived":peer.archived}})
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

fn assert_links(result: &Value) {
    let request = &result["request"];
    let account = request["authority"]["recipientId"].as_str().unwrap();
    let id = request["identity"]["requestId"].as_str().unwrap();
    assert_eq!(
        result["cardUrl"],
        format!("meatbox://request?account={account}&id={id}")
    );
    assert_eq!(
        result["openUrl"],
        format!("https://meatbox.app/request#account={account}&id={id}")
    );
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
            let expires = if state.lock().unwrap().expired {
                1
            } else {
                4102444800_i64
            };
            let bytes = json!({"token":BEARER,"endpoint":endpoint,"environmentId":LOCAL,
                "grantGeneration":format!("aaaaaaaa-1111-2222-3333-{generation:012}"),
                "expiresAt":expires})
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
        if path.ends_with("/conversation") {
            assert!(response.headers().contains_key("x-meatbox-account-id"));
            assert!(response.headers().contains_key("x-meatbox-config-version"));
            assert_eq!(response.headers()["cache-control"], "no-store");
            assert_eq!(response.headers()["vary"], "Authorization");
        }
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
    fn unclaimed(&self) -> Value {
        json!({"environmentId":self.environment,"threadId":THREAD})
    }
    async fn rpc(&self, name: &str, args: Value) -> Value {
        self.rpc_with(name, self.context(), args).await
    }
    async fn rpc_with(&self, name: &str, context: Value, mut args: Value) -> Value {
        args["context"] = context;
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
    async fn connect_projects(&self, projects: &Value) {
        let installation: String = self
            .db
            .query_row("SELECT installation_id FROM t3_installations", [], |r| {
                r.get(0)
            })
            .unwrap();
        self.api(
            "PUT",
            &format!("/v1/t3/installations/{installation}"),
            json!({"environmentId":self.environment,"projects":projects}).to_string(),
        )
        .await;
    }
    async fn connect_sibling(&self) -> Value {
        let demo: String = self
            .db
            .query_row("SELECT project_id FROM t3_installation_projects", [], |r| {
                r.get(0)
            })
            .unwrap();
        let reports = self.post("/v1/projects", json!({"slug":"reports"})).await;
        let projects = json!({(PROJECT):demo,(SIBLING):reports["projectId"]});
        self.connect_projects(&projects).await;
        projects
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
    fn wakes(&self, event: &str) -> usize {
        let account: String = self
            .db
            .query_row("SELECT account_id FROM accounts", [], |r| r.get(0))
            .unwrap();
        let key = json!([account, self.environment, THREAD, event]).to_string();
        let direct = format!("meatbox-{}", hex::encode(Sha256::digest(key)));
        let peer = self.peer.lock().unwrap();
        let hooks: HashSet<_> = peer.hooks.iter().map(Value::to_string).collect();
        let sent = peer
            .messages
            .iter()
            .filter(|m| m["clientRequestId"] == direct);
        sent.count() + hooks.iter().filter(|wake| wake.contains(event)).count()
    }
    async fn artifact(&self) -> String {
        let result = self
            .post(
                "/v1/requests",
                json!({
                    "project":"demo","mode":"publish","idempotencyKey":"reference",
                    "presentation":{"question":"Report","summary":"Signing failed",
                        "context":"Weekly results"},
                    "interaction":{"kind":"artifact","whatChanged":"New totals",
                        "sourceSummary":"Nightly build"},
                    "evidence":{"attachments":[]}
                }),
            )
            .await;
        result["requestId"].as_str().unwrap().into()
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
    async fn owner_view(&self, rid: &str) -> [Option<Value>; 3] {
        let find = |items: Value, id: &str, state: &str| {
            items
                .as_array()
                .unwrap()
                .iter()
                .rev()
                .find(|v| v.pointer(id) == Some(&json!(rid)))
                .map(|v| v.pointer(state).unwrap().clone())
        };
        let changes = self.api("GET", "/v1/sync?cursor=0", "").await["changes"].take();
        let snapshot = self.api("GET", "/v1/sync/snapshot", "").await["requests"].take();
        let search = self.api("GET", "/v1/search?q=Test", "").await["requests"].take();
        [
            find(
                changes,
                "/request/identity/requestId",
                "/request/revision/state",
            ),
            find(snapshot, "/identity/requestId", "/revision/state"),
            find(search, "/requestId", "/state"),
        ]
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
        "ALTER TABLE accounts DROP COLUMN show_real_after_previews;
        ALTER TABLE conversation_routes DROP COLUMN accepts_questions;
        ALTER TABLE push_registrations DROP COLUMN last_apns_reason;
        DROP TABLE push_clears;
        DROP TABLE live_sync_connections;
        ALTER TABLE push_deliveries DROP COLUMN not_before_ms;
        ALTER TABLE notification_intents DROP COLUMN event_seq;
        ALTER TABLE push_registrations DROP COLUMN sounds_enabled;
        DROP TABLE publisher_grants;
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
    assert_eq!(state, (16, "installation".into()));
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
    refused(
        &f.rpc("connect_return_route", args.clone()).await,
        "t3_challenge_expired",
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
    assert_links(&a);
    assert_links(&b);
    f.db.execute(
        "UPDATE idempotency_keys SET result_json =
        json_remove(result_json, '$.cardUrl', '$.openUrl')
        WHERE operation_kind = 'connect_return_route'",
        [],
    )
    .unwrap();
    let replay = f.rpc("connect_return_route", next.clone()).await;
    assert_eq!(replay, if a["replayed"] == true { a } else { b });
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
    refused(&f.rpc("connect_return_route", next).await, "not_staged");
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
        {
            let peer = f.peer.lock().unwrap();
            if hook {
                assert_eq!(peer.hooks[0]["requestId"], rid);
                assert_eq!(peer.hooks[0]["eventId"], eid);
            } else {
                assert_eq!(
                    peer.messages[0]["message"],
                    meatbox_harness::WAKE_INSTRUCTIONS
                );
            }
        }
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
async fn binding_without_a_t3_project_reads_it_from_t3_or_requires_it() {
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
    f.db.execute("DELETE FROM t3_return_bindings", []).unwrap();
    let account = request["request"]["authority"]["recipientId"]
        .as_str()
        .unwrap();
    let hook = json!({"schedule_task":meatbox_harness::webhook_task(account, &link)});
    let connect = |rid: &Value| {
        let mut args = f.binding(rid, &hook, true);
        args["context"] = context.clone();
        args.to_string()
    };
    let path = "/v1/t3/return-route";
    f.peer.lock().unwrap().missing = true;
    let offline = f.post("/v1/requests", stage("offline")).await;
    refused(&offline["routeIssue"], "t3_project_required");
    let args = connect(&offline["requestId"]);
    let (status, body) = f.send(&f.owner, "POST", path, args.clone()).await;
    assert_eq!(status, StatusCode::CONFLICT);
    refused(&body, "t3_project_required");
    f.peer.lock().unwrap().missing = false;
    let online = f.post("/v1/requests", stage("online")).await;
    assert_eq!(online["routeReady"], false, "{online}");
    assert!(online.get("routeIssue").is_none(), "{online}");
    assert_eq!(f.api("POST", path, args).await["published"], true);
    assert_eq!(
        f.number("SELECT count(*) FROM t3_return_bindings WHERE t3_project_id='project'"),
        1
    );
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
        c.credential_id,c.conversation_id,c.request_id,c.revision,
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
        assert!(fields["evidence"].is_object());
        assert_eq!(
            fields["comparisons"]["items"]["required"],
            json!(["name", "before", "after", "changes"])
        );
        let attachment = &fields["evidence"]["properties"]["attachments"]["items"]["properties"];
        assert!(attachment.get("path").is_none());
        let brief = &attachment["webBrief"]["properties"];
        assert_eq!(brief["minimumWidthPt"]["type"], "integer");
        for (field, description) in [
            ("desktopPreferred", "iOS renders HTML briefs directly"),
            ("minimumWidthPt", "Mac cards and inspector sheets"),
        ] {
            assert!(brief[field]["description"]
                .as_str()
                .unwrap()
                .contains(description));
        }
        let interaction = &fields["interaction"]["properties"];
        assert_eq!(
            interaction["choices"]["items"]["properties"]["requiresFullCoverage"]["type"],
            "boolean"
        );
        assert_eq!(
            interaction["comparisonManifest"]["properties"]["pairs"]["type"],
            "array"
        );
        let brief_description = attachment["webBrief"]["description"].as_str().unwrap();
        for phrase in ["http", "file", "relative", "HTTPS", "comparisons"] {
            assert!(brief_description.contains(phrase), "{brief_description}");
        }
        let comparisons_description = interaction["comparisonManifest"]["description"]
            .as_str()
            .unwrap();
        for phrase in ["comparisons", "exceptions", "missing sides", "no layout"] {
            assert!(
                comparisons_description.contains(phrase),
                "{comparisons_description}"
            );
        }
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
async fn mcp_comparisons_and_html_brief_diagnostics_are_reported() {
    let f = Fixture::new(LOCAL).await;
    let digest = format!("sha256:{}", "0".repeat(64));
    let malformed = f
        .rpc(
            "check",
            json!({"manifest":{"presentation":{"question":"Which pair?"},
                "interaction":{"kind":"choice","choices":[]},
                "evidence":{"attachments":null},"comparisons":[
                    {"name":"Phone","before":digest,"after":digest,"changes":"Labels"}]}}),
        )
        .await;
    assert_eq!(malformed["pass"], false, "{malformed}");
    assert!(
        malformed["issues"]
            .as_array()
            .unwrap()
            .iter()
            .any(|issue| issue["code"] == "invalid_evidence"),
        "{malformed}"
    );
    let healthy = f
        .rpc(
            "check",
            json!({"manifest":{"presentation":{"question":"Healthy?"},
                "interaction":{"kind":"response"}}}),
        )
        .await;
    assert_eq!(healthy["pass"], true, "{healthy}");
    let comparison = f
        .rpc(
            "check",
            json!({"manifest":{
                "presentation":{"question":"Which pair?"},
                "interaction":{"kind":"choice","choices":[
                    {"id":"yes","label":"Yes","effect":"Keep"},
                    {"id":"no","label":"No","effect":"Reject"}]},
                "comparisons":[{"name":"Phone weekly","before":digest,
                    "after":digest,"changes":"Labels" ,"layout":"side-by-side"}]
            }}),
        )
        .await;
    assert_eq!(comparison["pass"], false, "{comparison}");
    let messages = comparison["issues"]
        .as_array()
        .unwrap()
        .iter()
        .map(|issue| issue["message"].as_str().unwrap())
        .collect::<Vec<_>>();
    assert!(messages
        .iter()
        .any(|message| { message.contains("Phone weekly") && message.contains("before") }));
    assert!(messages
        .iter()
        .any(|message| { message.contains("Phone weekly") && message.contains("after") }));
    assert!(messages
        .iter()
        .any(|message| { message.contains("Phone weekly") && message.contains("layout") }));

    let comparison_case = |interaction: Value, pair: Value| {
        let input = json!({"manifest":{"presentation":{"question":"Which pair?"},
            "interaction":interaction,"comparisons":[pair]}});
        f.rpc("check", input)
    };
    for (pair, expected) in [
        (
            json!({"name":"","before":digest,"after":digest,"changes":"Labels"}),
            "name",
        ),
        (
            json!({"name":"Phone weekly","before":digest,"after":digest,"changes":""}),
            "changes",
        ),
        (
            json!({"name":"Phone weekly","before":"","after":digest,"changes":"Labels"}),
            "before",
        ),
        (
            json!({"name":"Phone weekly","before":digest,"after":"","changes":"Labels"}),
            "after",
        ),
    ] {
        let result = comparison_case(json!({"kind":"choice","choices":[]}), pair).await;
        assert_eq!(result["pass"], false, "{result}");
        assert!(
            result["issues"]
                .as_array()
                .unwrap()
                .iter()
                .any(|issue| { issue["message"].as_str().unwrap().contains(expected) }),
            "{result}"
        );
        assert!(
            result["issues"]
                .as_array()
                .unwrap()
                .iter()
                .all(|issue| { issue["fix"].as_str().unwrap().contains("prepare_upload") }),
            "{result}"
        );
    }
    let non_choice = comparison_case(
        json!({"kind":"response"}),
        json!({"name":"Phone weekly","before":digest,"after":digest,"changes":"Labels"}),
    )
    .await;
    assert_eq!(non_choice["pass"], false, "{non_choice}");
    assert!(non_choice["issues"]
        .as_array()
        .unwrap()
        .iter()
        .any(|issue| { issue["message"].as_str().unwrap().contains("choice") }));
    let invalid_digest = comparison_case(
        json!({"kind":"choice","choices":[]}),
        json!({"name":"Bad digest","before":"not-a-digest","after":digest,"changes":"Labels"}),
    )
    .await;
    assert_eq!(invalid_digest["pass"], false, "{invalid_digest}");
    assert!(invalid_digest["issues"]
        .as_array()
        .unwrap()
        .iter()
        .any(|issue| {
            issue["message"]
                .as_str()
                .unwrap()
                .contains("not a valid digest")
        }));
    let conflict = f
        .rpc(
            "check",
            json!({"manifest":{"presentation":{"question":"Which pair?"},
                "interaction":{"kind":"choice","choices":[],"comparisonManifest":{"pairs":[]}},
                "comparisons":[{"name":"Phone weekly","before":digest,"after":digest,"changes":"Labels"}]}}),
        )
        .await;
    assert_eq!(conflict["pass"], false, "{conflict}");
    assert!(conflict["issues"]
        .as_array()
        .unwrap()
        .iter()
        .any(|issue| { issue["message"].as_str().unwrap().contains("conflicts") }));
    let duplicate = f
        .rpc(
            "check",
            json!({"manifest":{"presentation":{"question":"Which pair?"},
                "interaction":{"kind":"choice","choices":[]},"comparisons":[
                    {"name":"Phone weekly","before":digest,"after":digest,"changes":"Labels"},
                    {"name":" phone   weekly ","before":digest,"after":digest,"changes":"More labels"}]}}),
        )
        .await;
    assert_eq!(duplicate["pass"], false, "{duplicate}");
    assert!(duplicate["issues"]
        .as_array()
        .unwrap()
        .iter()
        .any(|issue| { issue["code"] == "duplicate_comparison_name" }));

    let png = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR\0\0\0\x02\0\0\0\x03\x08\x06\0\0\0\0\0\0\0";
    let foreign_digest = format!("sha256:{}", hex::encode(Sha256::digest(png)));
    let foreign_project = f.post("/v1/projects", json!({"slug":"elsewhere"})).await;
    let upload = f
        .post(
            "/v1/uploads/init",
            json!({"project":"elsewhere","operationKind":"replyAttachment",
                "files":[{"digest":foreign_digest,"byteSize":png.len(),"mediaType":"image/png"}]}),
        )
        .await;
    assert_eq!(foreign_project["slug"], "elsewhere");
    f.api(
        "PUT",
        &format!(
            "/v1/uploads/{}",
            upload["uploads"][0]["uploadId"].as_str().unwrap()
        ),
        png.as_slice(),
    )
    .await;
    let foreign = f
        .rpc(
            "check",
            json!({"manifest":{"presentation":{"question":"Which pair?"},
                "interaction":{"kind":"choice","choices":[]},"comparisons":[
                    {"name":"Foreign","before":foreign_digest,"after":foreign_digest,"changes":"Labels"}]}}),
        )
        .await;
    assert_eq!(foreign["pass"], false, "{foreign}");
    assert!(foreign["issues"]
        .as_array()
        .unwrap()
        .iter()
        .any(|issue| { issue["message"].as_str().unwrap().contains("Foreign") }));

    let copy = json!({"id":"copy","label":"Phone","mediaType":"image/png",
        "accessibleDescription":"Phone screenshot","blindSafe":false,
        "contentBase64":base64::Engine::encode(&base64::engine::general_purpose::STANDARD, png)});
    let attached = f
        .rpc(
            "ask",
            json!({"idempotencyKey":"attach-image","manifest":{
                "presentation":{"question":"Does the phone view work?"},
                "evidence":{"attachments":[copy]},"interaction":{"kind":"response"}}}),
        )
        .await;
    assert!(attached["requestId"].is_string(), "{attached}");
    let mut pairs = json!({"presentation":{"question":"Which pair?"},
        "interaction":{"kind":"choice","allowCustomResponse":false,"optionalScopes":[],"choices":[
            {"id":"yes","label":"Yes","effect":"Keep"},
            {"id":"no","label":"No","effect":"Reject"}]},
        "comparisons":[{"name":"Phone weekly","before":foreign_digest,
            "after":foreign_digest,"changes":"Labels"}]});
    let paired = f.rpc("check", json!({"manifest":pairs})).await;
    assert_eq!(paired["pass"], true, "{paired}");
    pairs["evidence"] = json!({"attachments":[copy]});
    let repeated = f.rpc("check", json!({"manifest":pairs})).await;
    assert_eq!(repeated["pass"], false, "{repeated}");
    assert_eq!(
        repeated["issues"][0]["code"], "repeated_comparison_image",
        "{repeated}"
    );

    let html_manifest = |content: &str| {
        json!({"presentation":{"question":"Review the brief"},
            "evidence":{"attachments":[{"id":"brief","label":"brief.html",
                "accessibleDescription":"Review brief","mediaType":"text/html",
                "blindSafe":false,"contentText":content}]},
            "interaction":{"kind":"response"}})
    };
    let bad_addresses = [
        "http://example.invalid/a.png",
        "file:///tmp/b.png",
        "../c.png",
    ];
    let bad = f
        .rpc(
            "check",
            json!({"manifest":html_manifest(
                "<img src=\"http://example.invalid/a.png\"><img src=\"file:///tmp/b.png\"><img src=\"../c.png\">"
            )}),
        )
        .await;
    assert_eq!(bad["pass"], false, "{bad}");
    let issue = bad["issues"][0]["message"].as_str().unwrap();
    for address in bad_addresses {
        assert!(issue.contains(address), "{issue}");
    }

    let linked_manifest = html_manifest("<a href=\"http://example.invalid\">ordinary link</a><img src=\"https://cdn.example.invalid/a.png\">");
    let linked_check = f.rpc("check", json!({"manifest":linked_manifest})).await;
    assert_eq!(linked_check["pass"], true, "{linked_check}");
    assert!(linked_check["warnings"]
        .as_array()
        .unwrap()
        .iter()
        .any(|warning| warning["code"] == "linked_brief_images"));
    let ask_args = json!({"idempotencyKey":"html-warning",
        "manifest":linked_manifest});
    let ask = f.rpc("ask", ask_args.clone()).await;
    assert_eq!(ask["warnings"], linked_check["warnings"]);
    let replay = f.rpc("ask", ask_args).await;
    assert_eq!(replay["warnings"], ask["warnings"]);
    assert_eq!(
        f.number("SELECT count(*) FROM idempotency_keys WHERE result_json LIKE '%warnings%'"),
        0
    );

    let png = concat!(
        "<img src='data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lE",
        "QVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='>"
    );
    let embedded = f
        .rpc("check", json!({"manifest":html_manifest(&png.repeat(2))}))
        .await;
    assert_eq!(embedded["pass"], true, "{embedded}");
    assert!(embedded["warnings"]
        .as_array()
        .unwrap()
        .iter()
        .any(|warning| warning["code"] == "embedded_brief_images"));

    let mut revision_manifest = linked_manifest;
    revision_manifest["changeSummary"] = json!("Keep the linked image warning.");
    let revised = f
        .rpc(
            "revise",
            json!({"requestId":ask["requestId"],"baseRevision":1,
                "manifest":revision_manifest}),
        )
        .await;
    assert_eq!(revised["warnings"], ask["warnings"], "{revised}");
}

#[tokio::test(flavor = "multi_thread")]
async fn rest_create_rejects_unloadable_html_briefs() {
    let f = Fixture::new(LOCAL).await;
    let html = b"<img src=\"http://h.test/rest.png\">";
    let file = json!({
        "digest": format!("sha256:{}", hex::encode(Sha256::digest(html))),
        "byteSize": html.len(),
        "mediaType": "text/html"
    });
    let init = f
        .post(
            "/v1/uploads/init",
            json!({"project":"demo","operationKind":"publish","files":[file]}),
        )
        .await;
    f.api(
        "PUT",
        &format!(
            "/v1/uploads/{}",
            init["uploads"][0]["uploadId"].as_str().unwrap()
        ),
        html.as_slice(),
    )
    .await;
    let body = json!({"project":"demo","mode":"publish","idempotencyKey":"rest-html",
        "presentation":{"question":"Review the brief"},"interaction":{"kind":"artifact",
            "whatChanged":"Review brief","sourceSummary":"REST test"},
        "evidence":{"attachments":[{"id":"brief","mediaType":"text/html",
            "label":"brief.html","accessibleDescription":"Brief","blindSafe":false,
            "availability":{"kind":"present","digest":file["digest"],"byteSize":html.len()}}]}});
    let (status, result) = f
        .send(&f.owner, "POST", "/v1/requests", body.to_string())
        .await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY, "{result}");
    assert_eq!(result["code"], "validation_failed");
    assert!(
        result["issues"][0]["message"]
            .as_str()
            .unwrap()
            .contains("http://h.test/rest.png"),
        "{result}"
    );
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
    assert_links(&ask);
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
    assert_links(&revision);
    assert_links(&f.rpc("get", json!({"requestId":rid})).await);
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
    let inherited = f.rpc("revise", repinned.clone()).await;
    assert_eq!(inherited["request"]["presentation"]["threadUrl"], explicit);
    repinned["baseRevision"] = json!(2);
    let replacement = json!("https://example.com/threads/43");
    repinned["manifest"]["presentation"]["threadUrl"] = replacement.clone();
    let repinned = f.rpc("revise", repinned).await;
    assert_eq!(
        repinned["request"]["presentation"]["threadUrl"],
        replacement
    );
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
    assert_eq!(f.rpc("revise", update).await["code"], "not_waiting");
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

#[tokio::test(flavor = "multi_thread")]
async fn mcp_cancel_contract() {
    let f = Fixture::new(LOCAL).await;
    let list = f
        .post(
            "/mcp",
            json!({"jsonrpc":"2.0","id":1,"method":"tools/list"}),
        )
        .await;
    let tool = list["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .find(|t| t["name"] == "cancel")
        .unwrap();
    let schema = &tool["inputSchema"];
    assert_eq!(schema["additionalProperties"], false);
    assert_eq!(
        schema["required"],
        json!(["context", "requestId", "baseRevision", "reason"])
    );
    let props = &schema["properties"];
    assert_eq!(props["context"]["additionalProperties"], false);
    assert_eq!(props["requestId"]["type"], "string");
    assert_eq!(props["baseRevision"]["type"], "integer");
    assert_eq!(props["baseRevision"]["minimum"], 1);
    assert_eq!(props["reason"]["type"], "string");
    assert_eq!(props["replacementRequestId"]["type"], "string");
    assert_eq!(props["handledElsewhere"]["type"], "boolean");

    let valid = json!({
        "context": f.context(),
        "requestId": "req_demo",
        "baseRevision": 1,
        "reason": "Superseded by newer plan"
    });
    let mut bad_cases = Vec::new();
    for missing in ["context", "requestId", "baseRevision", "reason"] {
        let mut case = valid.clone();
        case.as_object_mut().unwrap().remove(missing);
        bad_cases.push(case);
    }
    for patch in [
        json!({"reason": ""}),
        json!({"reason": "   "}),
        json!({"baseRevision": 0}),
        json!({"handledElsewhere": "true"}),
        json!({"handledElsewhere": Value::Null}),
        json!({"replacementRequestId": Value::Null}),
        json!({"unknownKey": "nope"}),
    ] {
        let mut case = valid.clone();
        case.as_object_mut()
            .unwrap()
            .extend(patch.as_object().unwrap().clone());
        bad_cases.push(case);
    }
    for args in bad_cases {
        let error = f
            .post(
                "/mcp",
                json!({"jsonrpc":"2.0","id":1,"method":"tools/call",
                "params":{"name":"cancel","arguments":args}}),
            )
            .await;
        assert_eq!(error["error"]["code"], -32602, "{error} for {args}");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn mcp_cancel_staged_request_stays_private() {
    let f = Fixture::new(LOCAL).await;
    let asked = f.ask("staged-cancel").await;
    assert_eq!(asked["state"], "staged", "{asked}");
    let rid = asked["requestId"].as_str().unwrap();
    let binding = f.binding(&asked["requestId"], &asked["setup"]["outbound"], false);

    let cancelled = f
        .rpc(
            "cancel",
            json!({"requestId":rid,"baseRevision":1,"reason":"No longer needed"}),
        )
        .await;
    assert_eq!(cancelled["outcome"]["kind"], "cancelled", "{cancelled}");
    assert_eq!(cancelled["request"]["revision"]["state"], "cancelled");
    assert_eq!(cancelled["request"]["revision"]["revision"], 1);
    assert_eq!(
        f.number(&format!(
            "SELECT count(*) FROM request_revisions WHERE request_id='{rid}' AND published=1"
        )),
        0
    );
    assert_eq!(
        f.number(&format!(
            "SELECT published FROM active_requests WHERE request_id='{rid}'"
        )),
        0
    );
    assert_eq!(
        f.number(&format!(
            "SELECT count(*) FROM notification_intents WHERE request_id='{rid}'"
        )),
        0
    );

    let replayed = f.ask("staged-cancel").await;
    assert_eq!(replayed["replayed"], true, "{replayed}");
    assert_eq!(replayed["published"], false);
    assert_eq!(replayed["state"], "cancelled");
    assert!(replayed.get("setup").is_none());

    let connect = f.rpc("connect_return_route", binding).await;
    refused(&connect, "already_terminal");
    assert_eq!(f.number("SELECT count(*) FROM t3_return_bindings"), 0);
    assert_eq!(
        f.number(&format!(
            "SELECT published FROM active_requests WHERE request_id='{rid}'"
        )),
        0
    );
    let detail = f.rpc("get", json!({"requestId":rid})).await;
    assert_eq!(detail["request"]["revision"]["state"], "cancelled");
    assert_eq!(f.owner_view(rid).await, [None, None, None]);

    let published = f.bind(false).await;
    f.rpc(
        "cancel",
        json!({"requestId":published,"baseRevision":1,"reason":"No longer needed"}),
    )
    .await;
    assert_eq!(
        f.owner_view(&published).await,
        [
            Some(json!("cancelled")),
            Some(json!("cancelled")),
            Some(json!("cancelled"))
        ]
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn mcp_cancel_open_and_handled_elsewhere() {
    let f = Fixture::new(LOCAL).await;
    let rid = f.bind(false).await;
    assert_eq!(
        f.number(&format!(
            "SELECT count(*) FROM notification_intents WHERE request_id='{rid}'"
        )),
        1
    );

    let closed = f
        .rpc(
            "cancel",
            json!({
                "requestId": rid,
                "baseRevision": 1,
                "reason": "Decided in chat",
                "handledElsewhere": true
            }),
        )
        .await;
    assert_eq!(closed["outcome"]["kind"], "handledElsewhere", "{closed}");
    assert_eq!(closed["request"]["revision"]["state"], "handledElsewhere");
    assert_eq!(
        f.number(&format!(
            "SELECT count(*) FROM notification_intents WHERE request_id='{rid}'"
        )),
        0
    );

    let detail = f.rpc("get", json!({"requestId":rid})).await;
    assert_eq!(detail["request"]["revision"]["state"], "handledElsewhere");
    assert_eq!(detail["outcome"]["kind"], "handledElsewhere");

    let repeat = f
        .rpc(
            "cancel",
            json!({"requestId":rid,"baseRevision":1,"reason":"Repeat"}),
        )
        .await;
    assert_eq!(repeat["code"], "already_terminal", "{repeat}");
    assert_eq!(repeat["currentRevision"], 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn mcp_cancel_supersedes_only_owned_requests() {
    let f = Fixture::new(LOCAL).await;
    let first = f.bind(false).await;
    let second_resp = f.ask("second").await;
    assert_eq!(second_resp["state"], "open", "{second_resp}");
    let second = second_resp["requestId"].as_str().unwrap().to_owned();

    let self_replace = f
        .rpc(
            "cancel",
            json!({
                "requestId": first,
                "baseRevision": 1,
                "reason": "Self replace",
                "replacementRequestId": first
            }),
        )
        .await;
    assert_eq!(self_replace["code"], "invalid_request", "{self_replace}");

    let conflicting = f
        .rpc(
            "cancel",
            json!({
                "requestId": first,
                "baseRevision": 1,
                "reason": "Both flags",
                "replacementRequestId": second,
                "handledElsewhere": true
            }),
        )
        .await;
    assert_eq!(conflicting["code"], "invalid_request", "{conflicting}");

    let unchanged = f.rpc("get", json!({"requestId":first})).await;
    assert_eq!(unchanged["request"]["revision"]["state"], "open");
    assert!(unchanged["outcome"].is_null());

    let superseded = f
        .rpc(
            "cancel",
            json!({
                "requestId": first,
                "baseRevision": 1,
                "reason": "Replaced by second request",
                "replacementRequestId": second,
                "handledElsewhere": false
            }),
        )
        .await;
    assert_eq!(superseded["outcome"]["kind"], "superseded", "{superseded}");
    assert_eq!(superseded["request"]["revision"]["state"], "superseded");

    let first_detail = f.rpc("get", json!({"requestId":first})).await;
    assert_eq!(first_detail["request"]["revision"]["state"], "superseded");
    assert_eq!(first_detail["replacementRequestId"], second);

    let second_detail = f.rpc("get", json!({"requestId":second})).await;
    assert_eq!(second_detail["request"]["revision"]["state"], "open");
    assert!(second_detail["outcome"].is_null());
}

#[tokio::test(flavor = "multi_thread")]
async fn mcp_cancel_rejects_replacement_cycles() {
    let f = Fixture::new(LOCAL).await;
    let a = f.bind(false).await;
    let b = f.ask("second").await["requestId"].clone();
    let c = f.ask("third").await["requestId"].clone();
    let supersede = |rid: Value, replacement: Value| {
        f.rpc(
            "cancel",
            json!({"requestId":rid,"baseRevision":1,"reason":"Replaced",
                "replacementRequestId":replacement}),
        )
    };

    let first = supersede(json!(a), b.clone()).await;
    assert_eq!(first["outcome"]["kind"], "superseded", "{first}");
    let reverse = supersede(b.clone(), json!(a)).await;
    assert_eq!(reverse["code"], "invalid_request", "{reverse}");
    let unchanged = f.rpc("get", json!({"requestId":b})).await;
    assert_eq!(unchanged["request"]["revision"]["state"], "open");
    assert!(unchanged["replacementRequestId"].is_null());

    let second = supersede(b.clone(), c.clone()).await;
    assert_eq!(second["outcome"]["kind"], "superseded", "{second}");
    let closing = supersede(c.clone(), json!(a)).await;
    assert_eq!(closing["code"], "invalid_request", "{closing}");
    let tail = f.rpc("get", json!({"requestId":c})).await;
    assert_eq!(tail["request"]["revision"]["state"], "open");
    assert!(tail["replacementRequestId"].is_null());
    let middle = f.rpc("get", json!({"requestId":b})).await;
    assert_eq!(middle["replacementRequestId"], c);
}

#[tokio::test(flavor = "multi_thread")]
async fn mcp_cancel_rejects_foreign_thread_and_replacement() {
    let f = Fixture::new(LOCAL).await;
    let owned = f.ask("owned").await;
    let owned_id = owned["requestId"].as_str().unwrap();

    let foreign_ctx = json!({"environmentId":LOCAL,"threadId":"other","projectId":PROJECT});
    let foreign_ask = f
        .post(
            "/mcp",
            json!({
                "jsonrpc": "2.0",
                "id": 1,
                "method": "tools/call",
                "params": {
                    "name": "ask",
                    "arguments": {
                        "context": foreign_ctx,
                        "idempotencyKey": "foreign",
                        "manifest": {
                            "presentation": {"title": "Other", "question": "Other?"},
                            "evidence": {"attachments": []},
                            "interaction": {"kind": "response"}
                        }
                    }
                }
            }),
        )
        .await;
    assert_eq!(foreign_ask["result"]["isError"], false, "{foreign_ask}");
    let foreign_id = foreign_ask["result"]["structuredContent"]["requestId"]
        .as_str()
        .unwrap();

    let foreign_source = f
        .rpc(
            "cancel",
            json!({"requestId":foreign_id,"baseRevision":1,"reason":"Not mine"}),
        )
        .await;
    assert_eq!(foreign_source["code"], "forbidden", "{foreign_source}");

    let foreign_replacement = f
        .rpc(
            "cancel",
            json!({
                "requestId": owned_id,
                "baseRevision": 1,
                "reason": "Cross thread",
                "replacementRequestId": foreign_id
            }),
        )
        .await;
    assert_eq!(
        foreign_replacement["code"], "forbidden",
        "{foreign_replacement}"
    );

    let owned_detail = f.rpc("get", json!({"requestId":owned_id})).await;
    assert_eq!(owned_detail["request"]["revision"]["state"], "staged");
    assert!(owned_detail["replacementRequestId"].is_null());

    let foreign_detail = f
        .post(
            "/mcp",
            json!({
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": {
                    "name": "get",
                    "arguments": {"context": foreign_ctx, "requestId": foreign_id}
                }
            }),
        )
        .await;
    assert_eq!(
        foreign_detail["result"]["structuredContent"]["request"]["revision"]["state"],
        "staged"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn mcp_cancel_retires_pending_clarification() {
    let f = Fixture::new(LOCAL).await;
    let rid = f.bind(false).await;
    let clarification = f
        .post(
            &format!("/v1/requests/{rid}/clarifications"),
            json!({"requestId":rid,"baseRevision":1,"text":"Need detail?"}),
        )
        .await;
    let eid = clarification["event"]["eventId"].as_str().unwrap();
    wait(|| {
        f.number(&format!(
            "SELECT count(*) FROM delivery_events
             WHERE event_id='{eid}' AND delivery='transportAccepted'"
        )) == 1
    })
    .await;

    let cancelled = f
        .rpc(
            "cancel",
            json!({"requestId":rid,"baseRevision":1,"reason":"Withdrawn during clarification"}),
        )
        .await;
    assert_eq!(cancelled["outcome"]["kind"], "cancelled", "{cancelled}");
    assert_eq!(cancelled["request"]["revision"]["state"], "cancelled");

    let event = f.event(&rid, eid).await;
    assert_eq!(event["delivery"], "retired", "{event}");
    assert_eq!(
        f.number(&format!(
            "SELECT count(*) FROM delivery_events
             WHERE event_id='{eid}' AND lease_id IS NULL AND lease_until IS NULL"
        )),
        1
    );
    assert_eq!(
        f.number(&format!(
            "SELECT count(*) FROM delivery_events WHERE request_id='{rid}'"
        )),
        1
    );

    let late_ack = f.rpc("ack", json!({"eventId":eid})).await;
    assert_eq!(late_ack["delivery"], "retired", "{late_ack}");
    assert_eq!(f.event(&rid, eid).await["delivery"], "retired");
}

#[tokio::test(flavor = "multi_thread")]
async fn mcp_cancel_preserves_revision_and_authority_checks() {
    let f = Fixture::new(LOCAL).await;
    let rid = f.bind(false).await;
    let revised = f
        .rpc(
            "revise",
            json!({
                "requestId": rid,
                "baseRevision": 1,
                "manifest": {
                    "presentation": {"title": "Test", "question": "Updated?"},
                    "evidence": {"attachments": []},
                    "interaction": {"kind": "response"},
                    "changeSummary": "Clarify question."
                }
            }),
        )
        .await;
    assert_eq!(revised["revision"], 2, "{revised}");

    let stale = f
        .rpc(
            "cancel",
            json!({"requestId":rid,"baseRevision":1,"reason":"Stale attempt"}),
        )
        .await;
    assert_eq!(stale["code"], "stale_revision", "{stale}");
    assert_eq!(stale["currentRevision"], 2);

    let publisher = f
        .post(
            "/v1/credentials",
            json!({
                "credentialKind": "publisher",
                "label": "other-cli",
                "allowAllProjects": true,
                "allowedOperations": ["publish"]
            }),
        )
        .await;
    let other_token = publisher["token"].as_str().unwrap();
    let cancel_body = json!({"requestId":rid,"baseRevision":2,"reason":"Unauthorized"}).to_string();
    let cancel_path = format!("/v1/requests/{rid}/cancel");

    let (pub_status, pub_body) = f
        .send(other_token, "POST", &cancel_path, cancel_body.clone())
        .await;
    assert_eq!(pub_status, StatusCode::FORBIDDEN, "{pub_body}");

    let (install_status, install_body) = f.send(&f.agent, "POST", &cancel_path, cancel_body).await;
    assert_eq!(install_status, StatusCode::FORBIDDEN, "{install_body}");

    let closed = f
        .rpc(
            "cancel",
            json!({"requestId":rid,"baseRevision":2,"reason":"Closed at current revision"}),
        )
        .await;
    assert_eq!(closed["outcome"]["kind"], "cancelled", "{closed}");
    assert_eq!(closed["request"]["revision"]["state"], "cancelled");
    assert_eq!(closed["request"]["revision"]["revision"], 2);
}

#[tokio::test(flavor = "multi_thread")]
async fn mcp_cancel_reference_and_expired_requests() {
    let f = Fixture::new(LOCAL).await;
    let artifact = f
        .rpc(
            "ask",
            json!({
                "idempotencyKey": "artifact-cancel",
                "manifest": {
                    "interaction": {"kind": "artifact", "whatChanged": "Added preview."},
                    "presentation": {"question": "Proof preview"},
                    "evidence": {"attachments": []}
                }
            }),
        )
        .await;
    assert_eq!(artifact["state"], "reference", "{artifact}");
    let art_id = artifact["requestId"].as_str().unwrap();

    let withdrawn = f
        .rpc(
            "cancel",
            json!({"requestId":art_id,"baseRevision":1,"reason":"Withdrawn preview"}),
        )
        .await;
    assert_eq!(withdrawn["outcome"]["kind"], "cancelled", "{withdrawn}");
    assert_eq!(withdrawn["request"]["revision"]["state"], "cancelled");
    let art_detail = f.rpc("get", json!({"requestId":art_id})).await;
    assert_eq!(art_detail["request"]["revision"]["state"], "cancelled");

    let expires = time::OffsetDateTime::now_utc() + time::Duration::seconds(2);
    let at = expires
        .format(&time::format_description::well_known::Rfc3339)
        .unwrap();
    let expiring = f
        .rpc(
            "ask",
            json!({
                "idempotencyKey": "expiring-cancel",
                "manifest": {
                    "presentation": {"title": "Short", "question": "Still relevant?"},
                    "evidence": {"attachments": []},
                    "interaction": {"kind": "response"},
                    "expiresAt": at
                }
            }),
        )
        .await;
    assert_eq!(expiring["state"], "staged", "{expiring}");
    let exp_id = expiring["requestId"].as_str().unwrap();

    tokio::time::sleep(Duration::from_millis(2500)).await;
    let expired = f
        .rpc(
            "cancel",
            json!({"requestId":exp_id,"baseRevision":1,"reason":"Too late"}),
        )
        .await;
    assert_eq!(expired["code"], "expired", "{expired}");
    assert_eq!(expired["currentRevision"], 1);

    let exp_detail = f.rpc("get", json!({"requestId":exp_id})).await;
    assert_eq!(exp_detail["request"]["revision"]["state"], "staged");
    assert!(exp_detail["outcome"].is_null());
}

fn refused(error: &Value, code: &str) {
    assert_eq!(error["code"], code, "{error}");
    assert!(
        error["fix"].as_str().is_some_and(|fix| !fix.is_empty()),
        "{error}"
    );
}

fn card(key: &str, project: &str) -> Value {
    json!({"idempotencyKey":key,"project":project,"manifest":{
        "presentation":{"title":"Test","question":"What?"},
        "evidence":{"attachments":[]},"interaction":{"kind":"response"}}})
}

#[tokio::test(flavor = "multi_thread")]
async fn cross_project() {
    for (hook, claimed, in_manifest) in [
        (true, true, false),
        (false, true, false),
        (true, false, false),
        (false, false, false),
        (false, true, true),
    ] {
        let f = Fixture::new(LOCAL).await;
        let projects = f.connect_sibling().await;
        let context = if claimed { f.context() } else { f.unclaimed() };
        let call = |name: &'static str, args| f.rpc_with(name, context.clone(), args);
        let reports = |key| {
            let mut args = card(key, "reports");
            if in_manifest {
                args["manifest"]["project"] = args["project"].take();
                args.as_object_mut().unwrap().remove("project");
            }
            args
        };
        let staged = call("ask", reports("first")).await;
        assert_eq!(staged["state"], "staged", "{staged}");
        let setup = if hook {
            &staged["setup"]
        } else {
            &staged["setup"]["outbound"]
        };
        let args = f.binding(&staged["requestId"], setup, hook);
        let first = call("connect_return_route", args).await;
        assert_eq!(first["published"], true, "{first}");
        assert_eq!(first["projectId"], projects[SIBLING]);
        assert_eq!(
            first["request"]["presentation"]["threadUrl"],
            "t3-thread://v2/local/origin"
        );
        assert_eq!(
            f.number("SELECT count(*) FROM t3_return_bindings WHERE t3_project_id='project'"),
            1
        );
        let rid = first["requestId"].as_str().unwrap();
        let eid = f.answer(rid, None).await;
        wait(|| f.wakes(&eid) == 1).await;
        let read = call("get", json!({"requestId":rid,"eventId":eid})).await;
        assert_eq!(read["event"]["eventId"], eid, "{read}");
        let ack = call("ack", json!({"eventId":eid})).await;
        assert_eq!(ack["delivery"], "acknowledged", "{ack}");
        f.resume().await;

        let mut own = card("own", "demo");
        if claimed {
            own.as_object_mut().unwrap().remove("project");
        }
        let own = call("ask", own).await;
        assert_eq!(own["published"], true, "{own}");
        assert_eq!(own["projectId"], projects[PROJECT]);
        let next = call("ask", reports("next")).await;
        assert_eq!(next["published"], true, "{next}");
        assert_eq!(next["projectId"], projects[SIBLING]);
        assert_eq!(f.number("SELECT count(*) FROM t3_return_bindings"), 1);
        let rid = next["requestId"].as_str().unwrap();
        let asked = f
            .post(
                &format!("/v1/requests/{rid}/clarifications"),
                json!({"baseRevision":1,"text":"Which one?"}),
            )
            .await;
        let question = asked["event"]["eventId"].as_str().unwrap();
        wait(|| f.wakes(question) == 1).await;
        let reply = call(
            "reply",
            json!({"requestId":rid,"eventId":question,"text":"The first"}),
        )
        .await;
        assert_eq!(reply["request"]["revision"]["state"], "open", "{reply}");
        let mut manifest = card("", "")["manifest"].clone();
        manifest["changeSummary"] = json!("Reworded");
        let revised = call(
            "revise",
            json!({"requestId":rid,"baseRevision":1,"manifest":manifest}),
        )
        .await;
        assert_eq!(revised["revision"], 2, "{revised}");
        let cancelled = call(
            "cancel",
            json!({"requestId":rid,"baseRevision":2,"reason":"No longer needed"}),
        )
        .await;
        assert_eq!(cancelled["outcome"]["kind"], "cancelled", "{cancelled}");
        assert_eq!(f.wakes(&eid), 1);
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn prepared_uploads_follow_the_card_project() {
    let f = Fixture::new(LOCAL).await;
    let projects = f.connect_sibling().await;
    let bytes = "proof sheet";
    let digest = format!("sha256:{}", hex::encode(Sha256::digest(bytes)));
    let prepared = f
        .rpc(
            "prepare_upload",
            json!({"project":"reports","files":[
                {"digest":digest,"byteSize":bytes.len(),"mediaType":"text/plain"}]}),
        )
        .await;
    assert_eq!(
        prepared["resolvedProjectId"], projects[SIBLING],
        "{prepared}"
    );
    let upload = &prepared["uploads"][0];
    let path = url::Url::parse(upload["uploadUrl"].as_str().unwrap()).unwrap();
    f.api("PUT", path.path(), bytes).await;
    let mut args = card("unused", "reports");
    args.as_object_mut().unwrap().remove("idempotencyKey");
    args["manifest"]["evidence"]["attachments"] = json!([{"id":"proof","mediaType":"text/plain",
        "accessibleDescription":"The proof sheet","blindSafe":true,
        "availability":upload["availability"]}]);
    let checked = f.rpc("check", args).await;
    assert_eq!(checked["pass"], true, "{checked}");
    assert_eq!(checked["resolvedProject"]["projectId"], projects[SIBLING]);
}

#[tokio::test(flavor = "multi_thread")]
async fn talk_it_through_a_card_under_another_project() {
    let f = Fixture::new(LOCAL).await;
    let projects = f.connect_sibling().await;
    let staged = f.ask("own").await;
    let args = f.binding(&staged["requestId"], &staged["setup"]["outbound"], false);
    f.rpc("connect_return_route", args).await;
    let sent = f.rpc("ask", card("reports", "reports")).await;
    let rid = sent["requestId"].as_str().unwrap();
    let path = format!("/v1/requests/{rid}/conversation");
    assert_eq!(
        f.post(&path, json!({})).await["threadUrl"],
        "t3-thread://v2/local/origin"
    );
    assert!(f.peer.lock().unwrap().launches.is_empty());
    f.db.execute(
        "UPDATE request_revisions SET request_json=json_remove(request_json,
        '$.presentation.threadUrl','$.returnRoute.verifiedConversationLink')",
        [],
    )
    .unwrap();
    for removed in [PROJECT, SIBLING] {
        let mut kept = projects.clone();
        kept.as_object_mut().unwrap().remove(removed);
        f.connect_projects(&kept).await;
        let (status, body) = f.send(&f.owner, "POST", &path, "{}").await;
        assert_eq!(status, 503, "{body}");
        assert_eq!(body["code"], "t3_project_unavailable");
    }
    f.connect_projects(&projects).await;
    assert_eq!(
        f.post(&path, json!({})).await["threadUrl"],
        "t3-thread://v2/local/new%3Athread"
    );
    assert_eq!(f.peer.lock().unwrap().launches[0]["projectId"], PROJECT);
}

#[tokio::test(flavor = "multi_thread")]
async fn removing_either_project_holds_delivery() {
    for (hook, removed) in [
        (true, PROJECT),
        (true, SIBLING),
        (false, PROJECT),
        (false, SIBLING),
    ] {
        let f = Fixture::new(LOCAL).await;
        let projects = f.connect_sibling().await;
        let staged = f.rpc("ask", card("first", "reports")).await;
        let setup = if hook {
            &staged["setup"]
        } else {
            &staged["setup"]["outbound"]
        };
        let args = f.binding(&staged["requestId"], setup, hook);
        let bound = f.rpc("connect_return_route", args).await;
        assert_eq!(bound["published"], true, "{bound}");
        let rid = bound["requestId"].as_str().unwrap();
        let mut kept = projects.clone();
        kept.as_object_mut().unwrap().remove(removed);
        f.connect_projects(&kept).await;
        let eid = f.answer(rid, None).await;

        let read = f.rpc("get", json!({"requestId":rid})).await;
        refused(&read, "t3_project_not_connected");
        let own = f.rpc("ask", card("own", "demo")).await;
        if removed == PROJECT {
            assert_eq!(read["t3ProjectId"], PROJECT);
            refused(&own, "t3_project_not_connected");
        } else {
            assert_eq!(read["projectId"], projects[SIBLING]);
            assert_eq!(own["published"], true, "{own}");
        }
        f.resume().await;
        if !hook {
            wait(|| {
                f.number(
                    "SELECT count(*) FROM t3_delivery_attempts WHERE hold_reason='binding_changed'",
                ) == 1
            })
            .await;
        } else if removed == PROJECT {
            wait(|| {
                f.number(
                    "SELECT count(*) FROM delivery_events WHERE last_error='t3_setup_required'",
                ) == 1
            })
            .await;
        } else {
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
        assert_eq!(f.wakes(&eid), 0);
        f.connect_projects(&projects).await;
        if hook {
            wait(|| f.wakes(&eid) == 1).await;
        }
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_foreign_thread_learns_nothing() {
    let f = Fixture::new(LOCAL).await;
    f.connect_sibling().await;
    let staged = f.rpc("ask", card("first", "reports")).await;
    let rid = &staged["requestId"];
    let connect = f.binding(rid, &staged["setup"]["outbound"], false);
    let mut stale = connect.clone();
    stale["revision"] = json!(7);
    let mut manifest = card("", "")["manifest"].clone();
    manifest["changeSummary"] = json!("Reworded");
    let foreign = json!({"environmentId":LOCAL,"threadId":"other","projectId":SIBLING});
    for (name, args) in [
        ("connect_return_route", connect),
        ("connect_return_route", stale),
        (
            "challenge_return_route",
            json!({"requestId":rid,"revision":1}),
        ),
        ("get", json!({"requestId":rid})),
        (
            "revise",
            json!({"requestId":rid,"baseRevision":1,"manifest":manifest}),
        ),
        (
            "cancel",
            json!({"requestId":rid,"baseRevision":1,"reason":"Not mine"}),
        ),
    ] {
        let error = f.rpc_with(name, foreign.clone(), args).await;
        assert_eq!(error, json!({"code":"forbidden"}), "{name}");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn every_refused_connection_names_its_fix() {
    let f = Fixture::new(LOCAL).await;
    f.connect_sibling().await;
    let mut check = card("", "reports");
    check.as_object_mut().unwrap().remove("idempotencyKey");
    let mut elsewhere = f.context();
    elsewhere["projectId"] = json!("elsewhere");
    for (name, args) in [("check", check.clone()), ("ask", card("early", "reports"))] {
        let error = f.rpc_with(name, elsewhere.clone(), args.clone()).await;
        refused(&error, "t3_project_not_connected");
        assert_eq!(error["t3ProjectId"], "elsewhere");
        f.peer.lock().unwrap().missing = true;
        let error = f.rpc_with(name, f.unclaimed(), args).await;
        refused(&error, "t3_project_required");
        f.peer.lock().unwrap().missing = false;
    }
    assert_eq!(f.number("SELECT count(*) FROM requests"), 0);

    let staged = f
        .rpc_with("ask", f.unclaimed(), card("first", "reports"))
        .await;
    let args = f.binding(&staged["requestId"], &staged["setup"]["outbound"], false);
    let task = f.peer.lock().unwrap().task.clone();
    let connect = |context: Value, args: &Value| {
        let args = args.clone();
        f.rpc_with("connect_return_route", context, args)
    };
    let edited = |field: &str, value: Value| {
        let mut peer = f.peer.lock().unwrap();
        peer.task = task.clone();
        peer.task[field] = value;
    };

    edited("projectId", json!("elsewhere"));
    f.peer.lock().unwrap().home = Some("elsewhere".into());
    let error = connect(f.unclaimed(), &args).await;
    refused(&error, "t3_project_not_connected");
    assert_eq!(error["t3ProjectId"], "elsewhere");
    f.peer.lock().unwrap().home = None;

    for (field, value) in [("boundThreadId", "other"), ("projectId", SIBLING)] {
        edited(field, json!(value));
        let error = connect(f.unclaimed(), &args).await;
        refused(&error, "t3_task_elsewhere");
        assert_eq!(error["t3ProjectId"], PROJECT);
    }
    edited("projectId", json!(PROJECT));
    let mut sibling = f.context();
    sibling["projectId"] = json!(SIBLING);
    let error = connect(sibling, &args).await;
    refused(&error, "t3_task_elsewhere");
    assert_eq!(error["t3ProjectId"], PROJECT);

    edited("prompt", json!("private edit"));
    let error = connect(f.context(), &args).await;
    refused(&error, "t3_task_differs");
    assert_eq!(error["fields"], json!(["prompt"]));
    assert!(!error.to_string().contains("private edit"));

    edited("scheduledTaskId", json!("another"));
    refused(&connect(f.context(), &args).await, "t3_task_missing");

    edited("prompt", task["prompt"].clone());
    f.peer.lock().unwrap().archived = true;
    refused(&connect(f.context(), &args).await, "t3_thread_unavailable");
    f.peer.lock().unwrap().archived = false;
    f.peer.lock().unwrap().mode = Some("full-access".into());
    refused(&connect(f.context(), &args).await, "t3_thread_unavailable");
    f.peer.lock().unwrap().mode = None;

    let mut unknown = args.clone();
    unknown["nonce"] = json!("unknown");
    refused(
        &connect(f.context(), &unknown).await,
        "t3_challenge_expired",
    );
    let reads = f.peer.lock().unwrap().reads;
    f.peer.lock().unwrap().delay = Duration::from_millis(300);
    let (error, ()) = tokio::join!(connect(f.context(), &args), async {
        wait(|| f.peer.lock().unwrap().reads > reads).await;
        f.db.execute("UPDATE t3_binding_challenges SET consumed_at=1", [])
            .unwrap();
    });
    refused(&error, "t3_challenge_expired");
    let used = f.peer.lock().unwrap().reads;
    refused(&connect(f.context(), &args).await, "t3_challenge_expired");
    assert_eq!(f.peer.lock().unwrap().reads, used);
    f.db.execute(
        "UPDATE t3_binding_challenges SET consumed_at=NULL,expires_at=0",
        [],
    )
    .unwrap();
    refused(&connect(f.context(), &args).await, "t3_challenge_expired");
    assert_eq!(f.number("SELECT count(*) FROM t3_return_bindings"), 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn an_ambiguous_project_names_the_mcp_arguments() {
    let f = Fixture::new(LOCAL).await;
    f.connect_sibling().await;
    let mut args = card("", "");
    for key in ["idempotencyKey", "project"] {
        args.as_object_mut().unwrap().remove(key);
    }
    let error = f.rpc_with("check", f.unclaimed(), args).await;
    refused(&error, "project_ambiguous");
    assert_eq!(error["options"], json!(["demo", "reports"]));
    let fix = error["fix"].as_str().unwrap();
    assert!(fix.contains("context.projectId") && !fix.contains("-p "));
}

#[tokio::test(flavor = "multi_thread")]
async fn connecting_repairs_a_wrongly_recorded_t3_project() {
    let f = Fixture::new(LOCAL).await;
    f.connect_sibling().await;
    let mut staged = vec![];
    for key in ["first", "second", "third"] {
        staged.push(f.rpc("ask", card(key, "reports")).await);
    }
    let misfile = || {
        f.db.execute(
            "UPDATE t3_installation_requests SET t3_project_id='sibling'",
            [],
        )
        .unwrap();
    };
    let repaired = || {
        f.number(
            "SELECT count(*) FROM t3_installation_requests q JOIN requests r USING(request_id)
            WHERE q.t3_project_id='project' AND r.t3_project_id='project'",
        ) == 3
    };
    misfile();
    let setup = &staged[0]["setup"]["outbound"];
    let args = f.binding(&staged[0]["requestId"], setup, false);
    let task = args["scheduledTaskId"].clone();
    let first = f.rpc("connect_return_route", args).await;
    assert_eq!(first["published"], true, "{first}");
    assert!(repaired());
    misfile();
    let second = f
        .rpc(
            "connect_return_route",
            json!({"requestId":staged[1]["requestId"],"revision":1,"scheduledTaskId":task}),
        )
        .await;
    assert_eq!(second["published"], true, "{second}");
    assert!(repaired());
    misfile();
    let third = f.rpc("ask", card("third", "reports")).await;
    assert_eq!(third["published"], true, "{third}");
    assert!(repaired());
}

#[tokio::test]
async fn conversation_launch_requires_an_owner_and_a_published_card() {
    let f = Fixture::new(LOCAL).await;
    let staged = f.ask("held").await;
    let path = format!(
        "/v1/requests/{}/conversation",
        staged["requestId"].as_str().unwrap()
    );
    for (token, status, code) in [
        (&f.agent, 403, "forbidden"),
        (&f.owner, 409, "invalid_state"),
    ] {
        let (actual, body) = f.send(token, "POST", &path, "{}").await;
        assert_eq!(actual, status);
        assert_eq!(body["code"], code);
    }
    let rid = f.artifact().await;
    let path = format!("/v1/requests/{rid}/conversation");
    for (status, code) in [
        (503, "t3_not_connected"),
        (503, "t3_reconnect"),
        (503, "t3_unavailable"),
        (502, "t3_invalid_response"),
    ] {
        {
            let mut peer = f.peer.lock().unwrap();
            peer.missing = code == "t3_not_connected";
            peer.expired = code == "t3_reconnect";
            peer.no_provider = code == "t3_unavailable";
            peer.bad_receipt = code == "t3_invalid_response";
        }
        let (actual, body) = f.send(&f.owner, "POST", &path, "{}").await;
        assert_eq!(actual, status, "{body}");
        assert_eq!(body["code"], code);
    }
    f.db.execute(
        "INSERT INTO t3_installation_projects SELECT account_id,installation_id,
        'second',project_id FROM t3_installation_projects",
        [],
    )
    .unwrap();
    let (status, body) = f.send(&f.owner, "POST", &path, "{}").await;
    assert_eq!(status, 409);
    assert_eq!(body["code"], "t3_project_ambiguous");
    f.db.execute(
        "INSERT INTO t3_installation_requests SELECT installation_id,?,'project'
        FROM t3_installations",
        [&rid],
    )
    .unwrap();
    f.db.execute("UPDATE t3_installations SET revoked_at='today'", [])
        .unwrap();
    let (status, body) = f.send(&f.owner, "POST", &path, "{}").await;
    assert_eq!(status, 503);
    assert_eq!(body["code"], "t3_project_unavailable");
    assert_eq!(f.peer.lock().unwrap().launches.len(), 1);
}

#[tokio::test]
async fn conversation_launch_uses_the_mapped_environment_or_scratch() {
    for environment in ["linked", "offline", "unmapped"] {
        let f = Fixture::new(environment).await;
        let rid = f.artifact().await;
        let path = format!("/v1/requests/{rid}/conversation");
        if environment == "unmapped" {
            f.db.execute("DELETE FROM t3_installation_projects", [])
                .unwrap();
        }
        let (status, body) = f.send(&f.owner, "POST", &path, "{}").await;
        if environment == "offline" {
            assert_eq!(status, 503);
            assert_eq!(body["code"], "t3_offline");
            continue;
        }
        assert_eq!(status, 200, "{body}");
        f.peer.lock().unwrap().missing = true;
        assert_eq!(f.post(&path, json!({})).await, body);
        let peer = f.peer.lock().unwrap();
        assert_eq!(peer.launches.len(), 1);
        let args = &peer.launches[0];
        let env = if environment == "unmapped" {
            assert_eq!(args["scratch"], true);
            assert!(args.get("projectId").is_none());
            LOCAL
        } else {
            assert_eq!(args["projectId"], PROJECT);
            assert!(args.get("scratch").is_none());
            environment
        };
        assert_eq!(args["environmentId"], env);
        assert_eq!(
            args["modelSelection"],
            json!({"instanceId":"primary","model":"gpt-test"})
        );
        assert_eq!(
            body["threadUrl"],
            format!("t3-thread://v2/{env}/new%3Athread")
        );
        let message = args["message"].as_str().unwrap();
        for detail in [
            "Weekly results",
            "Signing failed",
            "New totals",
            "Nightly build",
            "meatbox://request",
        ] {
            assert!(message.contains(detail), "{detail}: {message}");
        }
        assert_eq!(args["runtimeMode"], "approval-required");
        assert!(!message.contains("returnRoute") && !message.contains(BEARER));
    }
}

#[tokio::test]
async fn conversation_race_preserves_an_answer_and_logs_the_link_once() {
    let f = Fixture::new(LOCAL).await;
    let response = f
        .post(
            "/v1/requests",
            json!({"project":"demo","mode":"publish",
        "idempotencyKey":"legacy","presentation":{"question":"Ship?",
        "threadUrl":"https://example.invalid/old"},"interaction":{"kind":"response"},
        "evidence":{"attachments":[]}}),
        )
        .await;
    let rid = response["requestId"].as_str().unwrap();
    f.db.execute(
        "UPDATE request_revisions SET request_json=json_remove(request_json,
        '$.presentation.threadUrl','$.returnRoute.verifiedConversationLink')",
        [],
    )
    .unwrap();
    let path = format!("/v1/requests/{rid}/conversation");
    let pause = Arc::new(Notify::new());
    f.peer.lock().unwrap().pause = Some(pause.clone());
    let detail = format!("/v1/requests/{rid}");
    let (first, second) = tokio::join!(f.post(&path, json!({})), async {
        wait(|| !f.peer.lock().unwrap().launches.is_empty()).await;
        f.answer(rid, None).await;
        let mut expected = f.api("GET", &detail, "").await["request"].clone();
        let count = f.number("SELECT count(*) FROM cursor_log");
        let winner = f.post(&path, json!({})).await;
        pause.notify_one();
        expected["presentation"]["threadUrl"] = winner["threadUrl"].clone();
        assert_eq!(f.api("GET", &detail, "").await["request"], expected);
        (winner, count)
    });
    assert_eq!(first, second.0);
    assert_eq!(f.post(&path, json!({})).await, first);
    assert_eq!(f.number("SELECT count(*) FROM cursor_log"), second.1 + 1);
    let peer = f.peer.lock().unwrap();
    assert_eq!(peer.launches.len(), 2);
    assert_eq!(peer.launches[0], peer.launches[1]);
    assert_eq!(
        peer.launches[0]["clientRequestId"],
        format!("meatbox-conversation-{rid}")
    );
}
