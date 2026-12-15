use super::*;
use crate::support::*;
use std::sync::OnceLock;
use tokio::sync::mpsc::{unbounded_channel, UnboundedReceiver};

type Acker = Arc<OnceLock<Client>>;

async fn receiver(acker: Acker) -> (String, UnboundedReceiver<Value>) {
    let (sender, posts) = unbounded_channel();
    let app = axum::Router::new().route(
        "/hook",
        axum::routing::post(move |Json(body): Json<Value>| {
            let sender = sender.clone();
            let acker = acker.clone();
            async move {
                if let Some(device) = acker.get() {
                    let eid = body["eventId"].as_str().unwrap();
                    device
                        .call(
                            "POST",
                            &format!("/events/{eid}/ack"),
                            json!({"eventId":eid,"ownerConsumerId":body["ownerConsumerId"],
                                "conversationId":body["conversationId"]}),
                            200,
                        )
                        .await;
                }
                sender.send(body).unwrap();
                StatusCode::NO_CONTENT
            }
        }),
    );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/hook", listener.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (url, posts)
}

struct Hooked {
    url: String,
    inbox: Inbox,
    device: Client,
    device_id: String,
    eid: String,
    posts: UnboundedReceiver<Value>,
}

async fn hooked() -> Hooked {
    hooked_with(Acker::default()).await
}

async fn hooked_with(acker: Acker) -> Hooked {
    let (url, posts) = receiver(acker).await;
    let inbox = Inbox::with(Webhooks::AllowPrivate).await;
    let row = inbox
        .owner
        .call(
            "POST",
            "/credentials",
            json!({"credentialKind":"owner_device","allowAllProjects":true,
                "label":"device","allowedOperations":["*"]}),
            201,
        )
        .await;
    let device = Client {
        router: inbox.service.router(),
        token: row["token"].as_str().unwrap().into(),
    };
    device
        .call(
            "PUT",
            "/conversations/hooked/route",
            json!({"transport":"webhook","webhookUrl":&url}),
            200,
        )
        .await;
    let mut input = command();
    input["conversationId"] = json!("hooked");
    let rid = device.call("POST", "/requests", input, 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    let eid = inbox
        .owner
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
    Hooked {
        url,
        inbox,
        device,
        device_id: row["credentialId"].as_str().unwrap().into(),
        eid,
        posts,
    }
}

async fn write(db: &App, sql: String) {
    db.clone()
        .transaction(Access::Write, move |conn, _| {
            conn.execute_batch(&sql)?;
            Ok(((), true))
        })
        .await
        .unwrap()
}

async fn delivery(db: &App, eid: &str) -> String {
    let eid = eid.to_owned();
    db.clone()
        .transaction(Access::Read, move |conn, _| {
            let state = conn.query_row(
                "SELECT delivery FROM delivery_events WHERE event_id=?",
                [eid],
                |r| r.get(0),
            )?;
            Ok((state, true))
        })
        .await
        .unwrap()
}

#[tokio::test(flavor = "multi_thread")]
async fn queued_posts_recheck_delivery_route_and_credential() {
    for change in [
        "none",
        "acknowledged",
        "retired",
        "revoked",
        "expired",
        "unscoped",
        "handedOff",
    ] {
        let mut hook = hooked().await;
        let db = hook.inbox.service.db.clone();
        let owner = &hook.inbox.owner;
        let (eid, device_id) = (&hook.eid, &hook.device_id);
        let job = queued(&db).await;
        match change {
            "acknowledged" => {
                hook.device
                    .call(
                        "POST",
                        &format!("/events/{eid}/ack"),
                        json!({"eventId":eid,"ownerConsumerId":device_id,
                            "conversationId":"hooked"}),
                        200,
                    )
                    .await;
            }
            "retired" => {
                write(&db, "UPDATE delivery_events SET delivery='retired'".into()).await;
            }
            "revoked" => {
                owner
                    .call(
                        "POST",
                        &format!("/credentials/{device_id}/revoke"),
                        json!({}),
                        200,
                    )
                    .await;
            }
            "expired" => {
                let sql = format!(
                    "UPDATE credentials SET expires_at=1 WHERE credential_id='{device_id}'"
                );
                write(&db, sql).await;
            }
            "unscoped" => {
                let sql = format!(
                    "UPDATE credentials SET allow_all_projects=0 WHERE credential_id='{device_id}'"
                );
                write(&db, sql).await;
            }
            "handedOff" => {
                let successor = owner.call("GET", "/session", Value::Null, 200).await;
                hook.device
                    .call(
                        "PUT",
                        "/conversations/hooked/route",
                        json!({"ownerConsumerId":successor["credentialId"],"handoff":true,
                            "webhookUrl":hook.url}),
                        200,
                    )
                    .await;
            }
            _ => {}
        }
        send(&db, &agent(Webhooks::AllowPrivate), job)
            .await
            .unwrap();
        assert_eq!(hook.posts.try_recv().is_ok(), change == "none", "{change}");
    }
}

async fn queued(db: &App) -> Job {
    db.clone()
        .transaction(Access::Read, |conn, account| {
            Ok((select(conn, account, None, "[]")?, true))
        })
        .await
        .unwrap()
        .unwrap()
}

async fn last_error(db: &App, eid: &str) -> Option<String> {
    let eid = eid.to_owned();
    db.clone()
        .transaction(Access::Read, move |conn, _| {
            let error = conn.query_row(
                "SELECT last_error FROM delivery_events WHERE event_id=?",
                [eid],
                |r| r.get(0),
            )?;
            Ok((error, true))
        })
        .await
        .unwrap()
}

#[tokio::test(flavor = "multi_thread")]
async fn receiver_ack_inside_its_handler_is_not_blocked() {
    let acker = Acker::default();
    let mut hook = hooked_with(acker.clone()).await;
    acker.set(hook.device.clone()).ok().unwrap();
    let db = hook.inbox.service.db.clone();
    let job = queued(&db).await;
    let start = std::time::Instant::now();
    send(&db, &agent(Webhooks::AllowPrivate), job)
        .await
        .unwrap();
    assert!(
        start.elapsed() < Duration::from_secs(5),
        "{:?}",
        start.elapsed()
    );
    assert!(hook.posts.try_recv().is_ok());
    assert_eq!(delivery(&db, &hook.eid).await, "acknowledged");
    assert_eq!(last_error(&db, &hook.eid).await, None);
}

#[tokio::test(flavor = "multi_thread")]
async fn attempt_ends_at_credential_expiry() {
    let hook = hooked().await;
    let db = hook.inbox.service.db.clone();
    let silent = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/hook", silent.local_addr().unwrap());
    tokio::spawn(async move {
        let mut held = vec![];
        loop {
            held.push(silent.accept().await.unwrap().0);
        }
    });
    write(
        &db,
        format!(
            "UPDATE conversation_routes SET webhook_url='{url}';
            UPDATE credentials SET expires_at={} WHERE credential_id='{}'",
            now() + 2,
            hook.device_id
        ),
    )
    .await;
    let job = queued(&db).await;
    let start = std::time::Instant::now();
    send(&db, &agent(Webhooks::AllowPrivate), job)
        .await
        .unwrap();
    assert!(
        start.elapsed() < std::time::Duration::from_secs(3),
        "{:?}",
        start.elapsed()
    );
    assert!(last_error(&db, &hook.eid).await.is_some());
    assert_eq!(delivery(&db, &hook.eid).await, "saved");
}

#[tokio::test(flavor = "multi_thread")]
async fn attempt_without_expiry_waits_for_a_slow_receiver() {
    let hook = hooked().await;
    let db = hook.inbox.service.db.clone();
    let slow = axum::Router::new().route(
        "/hook",
        axum::routing::post(|| async {
            tokio::time::sleep(Duration::from_secs(6)).await;
            StatusCode::NO_CONTENT
        }),
    );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/hook", listener.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(listener, slow).await.unwrap() });
    write(
        &db,
        format!("UPDATE conversation_routes SET webhook_url='{url}'"),
    )
    .await;
    let job = queued(&db).await;
    assert_eq!(job.expires_at, None);
    send(&db, &agent(Webhooks::AllowPrivate), job)
        .await
        .unwrap();
    assert_eq!(last_error(&db, &hook.eid).await, None);
    assert_eq!(delivery(&db, &hook.eid).await, "transportAccepted");
}

async fn reopen(dir: &std::path::Path) {
    let start = std::time::Instant::now();
    while Service::open(
        dir.into(),
        "https://inbox.example".into(),
        false,
        Webhooks::AllowPrivate,
    )
    .await
    .is_err()
    {
        assert!(start.elapsed() < Duration::from_secs(5));
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

async fn silent() -> (String, UnboundedReceiver<()>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/hook", listener.local_addr().unwrap());
    let (accepted, connected) = unbounded_channel();
    tokio::spawn(async move {
        let mut held = vec![];
        loop {
            held.push(listener.accept().await.unwrap().0);
            accepted.send(()).unwrap();
        }
    });
    (url, connected)
}

#[tokio::test(flavor = "multi_thread")]
async fn stopped_service_skips_a_queued_post_and_releases_its_directory() {
    let Hooked {
        inbox,
        device,
        mut posts,
        eid,
        ..
    } = hooked().await;
    let Inbox {
        service,
        owner,
        dir,
    } = inbox;
    let db = service.db.clone();
    write(
        &db,
        format!("UPDATE delivery_events SET next_retry_at=unixepoch()+3600 WHERE event_id='{eid}'"),
    )
    .await;
    let job = queued(&db).await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let serving = tokio::spawn(service.serve(listener, std::future::pending()));
    tokio::time::sleep(Duration::from_millis(200)).await;
    serving.abort();
    assert!(serving.await.unwrap_err().is_cancelled());
    send(&db, &agent(Webhooks::AllowPrivate), job)
        .await
        .unwrap();
    assert!(posts.try_recv().is_err());
    drop((db, owner, device));
    reopen(dir.path()).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn stalled_post_releases_the_directory() {
    let Hooked { inbox, device, .. } = hooked().await;
    let Inbox {
        service,
        owner,
        dir,
    } = inbox;
    let db = service.db.clone();
    let (stalled, mut connected) = silent().await;
    write(
        &db,
        format!("UPDATE conversation_routes SET webhook_url='{stalled}'"),
    )
    .await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let serving = tokio::spawn(service.serve(listener, std::future::pending()));
    tokio::time::timeout(Duration::from_secs(5), connected.recv())
        .await
        .unwrap()
        .unwrap();
    serving.abort();
    assert!(serving.await.unwrap_err().is_cancelled());
    drop((db, owner, device));
    reopen(dir.path()).await;
}

#[test]
fn stalled_webhooks_do_not_block_sql() {
    tokio::runtime::Builder::new_multi_thread()
        .max_blocking_threads(2)
        .enable_all()
        .build()
        .unwrap()
        .block_on(async {
            let hook = hooked().await;
            let db = hook.inbox.service.db.clone();
            for key in ["second", "third"] {
                let mut input = command();
                input["conversationId"] = json!("hooked");
                input["idempotencyKey"] = json!(key);
                let rid = hook.device.call("POST", "/requests", input, 200).await["requestId"]
                    .as_str()
                    .unwrap()
                    .to_owned();
                let mut answer = submission(&rid);
                answer["idempotencyKey"] = json!(key);
                hook.inbox
                    .owner
                    .call("POST", &format!("/requests/{rid}/answer"), answer, 200)
                    .await;
            }
            let (stalled, mut connected) = silent().await;
            write(
                &db,
                format!("UPDATE conversation_routes SET webhook_url='{stalled}'"),
            )
            .await;
            let dispatcher = tokio::spawn(dispatch(db.clone()));
            tokio::time::timeout(Duration::from_secs(5), async {
                for _ in 0..3 {
                    connected.recv().await.unwrap();
                }
                hook.inbox
                    .owner
                    .call("GET", "/requests", Value::Null, 200)
                    .await;
            })
            .await
            .unwrap();
            dispatcher.abort();
        })
}

#[tokio::test(flavor = "multi_thread")]
async fn rerouted_event_leaves_a_stalled_attempt() {
    let mut hook = hooked().await;
    let db = hook.inbox.service.db.clone();
    let (stalled, mut connected) = silent().await;
    write(
        &db,
        format!("UPDATE conversation_routes SET webhook_url='{stalled}'"),
    )
    .await;
    let dispatcher = tokio::spawn(dispatch(db.clone()));
    tokio::time::timeout(Duration::from_secs(5), connected.recv())
        .await
        .unwrap()
        .unwrap();
    hook.device
        .call(
            "PUT",
            "/conversations/hooked/route",
            json!({"transport":"webhook","webhookUrl":&hook.url}),
            200,
        )
        .await;
    let post = tokio::time::timeout(Duration::from_secs(5), hook.posts.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(post["eventId"], json!(hook.eid));
    dispatcher.abort();
}

#[tokio::test(flavor = "multi_thread")]
async fn silent_receiver_does_not_stall_other_destinations() {
    let mut hook = hooked().await;
    let db = hook.inbox.service.db.clone();
    let (stalled, mut connected) = silent().await;
    write(
        &db,
        format!("UPDATE conversation_routes SET webhook_url='{stalled}'"),
    )
    .await;
    let dispatcher = tokio::spawn(dispatch(db.clone()));
    tokio::time::timeout(Duration::from_secs(5), connected.recv())
        .await
        .unwrap()
        .unwrap();
    hook.device
        .call(
            "PUT",
            "/conversations/healthy/route",
            json!({"transport":"webhook","webhookUrl":&hook.url}),
            200,
        )
        .await;
    let mut input = command();
    input["conversationId"] = json!("healthy");
    input["idempotencyKey"] = json!("healthy");
    let rid = hook.device.call("POST", "/requests", input, 200).await["requestId"]
        .as_str()
        .unwrap()
        .to_owned();
    let mut answer = submission(&rid);
    answer["idempotencyKey"] = json!("healthy");
    let answered = hook
        .inbox
        .owner
        .call("POST", &format!("/requests/{rid}/answer"), answer, 200)
        .await;
    let post = tokio::time::timeout(Duration::from_secs(5), hook.posts.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(post["eventId"], answered["event"]["eventId"]);
    assert_eq!(delivery(&db, &hook.eid).await, "saved");
    dispatcher.abort();
}
