use super::*;
use crate::support::*;
use tokio::sync::mpsc::{unbounded_channel, UnboundedReceiver};

async fn receiver() -> (String, UnboundedReceiver<Value>) {
    let (sender, posts) = unbounded_channel();
    let app = axum::Router::new().route(
        "/hook",
        axum::routing::post(move |Json(body): Json<Value>| {
            let sender = sender.clone();
            async move {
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
    let (url, posts) = receiver().await;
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
        let queued = db
            .clone()
            .transaction(Access::Read, |conn, account| {
                Ok((select(conn, account, None)?, true))
            })
            .await
            .unwrap()
            .unwrap();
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
        send(&db, &agent(Webhooks::AllowPrivate), queued)
            .await
            .unwrap();
        assert_eq!(hook.posts.try_recv().is_ok(), change == "none", "{change}");
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn cancelled_ack_commits_under_the_dispatch_lock() {
    let hook = hooked().await;
    let db = hook.inbox.service.db.clone();
    let (locked, wait_locked) = std::sync::mpsc::channel();
    let (release, wait_release) = std::sync::mpsc::channel::<()>();
    let holder = db.clone();
    let thread = std::thread::spawn(move || {
        let _held = holder.dispatch.lock().unwrap();
        locked.send(()).unwrap();
        wait_release.recv().unwrap();
    });
    wait_locked.recv().unwrap();
    let device = hook.device.clone();
    let body = json!({"eventId":hook.eid,"ownerConsumerId":hook.device_id,
        "conversationId":"hooked"});
    let path = format!("/events/{}/ack", hook.eid);
    let ack = tokio::spawn(async move { device.call("POST", &path, body, 200).await });
    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
    ack.abort();
    assert!(ack.await.unwrap_err().is_cancelled());
    assert_eq!(delivery(&db, &hook.eid).await, "saved");
    release.send(()).unwrap();
    thread.join().unwrap();
    let start = std::time::Instant::now();
    while delivery(&db, &hook.eid).await != "acknowledged" {
        assert!(start.elapsed() < std::time::Duration::from_secs(5));
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
    }
}
