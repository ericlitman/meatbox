use super::{Service, Webhooks};
use serde_json::Value;
#[path = "mod.rs"]
mod support;
use support::*;

#[tokio::test]
async fn atomic_answer_rollback_on_injected_abort() {
    let inbox = Inbox::open().await;
    let rid = inbox.owner.create().await;
    let path = format!("/requests/{rid}/answer");
    let snapshot = inbox
        .owner
        .call("GET", "/sync/snapshot", Value::Null, 200)
        .await;
    inbox
        .service
        .db
        .clone()
        .transaction(true, |conn, _| {
            conn.execute_batch(
                "CREATE TEMP TRIGGER abort_event BEFORE INSERT ON delivery_events
            BEGIN SELECT RAISE(ABORT,'injected'); END;",
            )?;
            Ok(((), true))
        })
        .await
        .unwrap();
    inbox.owner.call("POST", &path, submission(&rid), 409).await;
    assert_eq!(
        inbox
            .owner
            .call("GET", "/sync/snapshot", Value::Null, 200)
            .await,
        snapshot
    );
    inbox
        .service
        .db
        .clone()
        .transaction(true, |conn, _| {
            conn.execute_batch("DROP TRIGGER abort_event")?;
            Ok(((), true))
        })
        .await
        .unwrap();
    let path_db = inbox.dir.path().join("meatbox.sqlite3");
    let partial = tokio::task::spawn_blocking(move || {
        let conn = rusqlite::Connection::open(path_db).unwrap();
        conn.query_row("SELECT count(outcome_event_id) FROM requests", [], |r| {
            r.get::<_, i64>(0)
        })
        .unwrap()
    })
    .await
    .unwrap();
    assert_eq!(partial, 0);
    let retry = inbox.owner.call("POST", &path, submission(&rid), 200).await;
    assert_eq!(retry["replay"], false);
}
