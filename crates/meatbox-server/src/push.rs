use super::*;
use axum::{extract::Query, routing::put};
use futures_util::{future::BoxFuture, stream::FuturesUnordered, StreamExt};
use std::{
    collections::HashSet,
    sync::{Mutex, PoisonError},
    time::Duration,
};

pub(super) type InFlight = Mutex<HashSet<(String, String)>>;

pub trait PushProvider: Send + Sync {
    fn available(&self) -> bool {
        true
    }

    fn send<'a>(&'a self, notification: &'a Notification) -> BoxFuture<'a, Delivery>;
}

pub struct NoopPushProvider;

impl PushProvider for NoopPushProvider {
    fn available(&self) -> bool {
        false
    }

    fn send<'a>(&'a self, _: &'a Notification) -> BoxFuture<'a, Delivery> {
        Box::pin(async { Delivery::Disabled })
    }
}

pub enum Delivery {
    Disabled,
    Response {
        status: StatusCode,
        reason: Option<String>,
        timestamp_ms: Option<i64>,
    },
    Unavailable,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum PushKind {
    Alert,
    Clear,
}

pub struct Notification {
    pub kind: PushKind,
    pub platform: String,
    pub environment: String,
    pub token_hex: String,
    pub request_id: String,
    pub payload: Value,
    pub expires_at: Option<i64>,
    pub(crate) credential_id: String,
    pub(crate) rotated_at: i64,
    pub(crate) registered_at: i64,
    pub(crate) event_seq: i64,
}

pub(super) fn routes() -> Router<App> {
    Router::new()
        .route("/v1/devices/push", put(register).delete(remove))
        .route("/v1/devices/active-review", put(review))
        .route("/v1/notifications/status", get(status))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Registration {
    device_id: String,
    platform: String,
    environment: String,
    token_hex: String,
    push_enabled: Option<bool>,
    preview_mode: Option<String>,
    quiet_artifacts_muted: Option<bool>,
    sounds_enabled: Option<bool>,
    token_refreshed: Option<bool>,
}

async fn register(auth: Auth, Json(input): Json<Registration>) -> Result<Response> {
    auth.run(move |conn, account, owner| {
        owner.require_owner()?;
        let token = input.token_hex.to_ascii_lowercase();
        let preview = input.preview_mode.as_deref().unwrap_or("generic");
        if input.device_id.trim().is_empty()
            || token.is_empty()
            || !token.len().is_multiple_of(2)
            || !token.bytes().all(|b| b.is_ascii_hexdigit())
            || !matches!(input.platform.as_str(), "ios" | "macos")
            || !matches!(input.environment.as_str(), "sandbox" | "production")
            || !matches!(preview, "generic" | "hidden")
        {
            return Err(INVALID);
        }
        let refreshed = input.token_refreshed.unwrap_or(false);
        let quiet = input.quiet_artifacts_muted.unwrap_or(true);
        if !refreshed
            && conn.execute(
                "UPDATE push_registrations SET preview_mode=?3,quiet_artifacts_muted=?4,
                 sounds_enabled=COALESCE(?5,sounds_enabled)
                 WHERE account_id=?1 AND credential_id=?2 AND token_hex IS NULL",
                params![
                    account.account_id,
                    owner.credential_id,
                    preview,
                    quiet,
                    input.sounds_enabled
                ],
            )? == 1
        {
            return Ok(StatusCode::NO_CONTENT.into_response());
        }
        let enabled = input.push_enabled.unwrap_or(true);
        conn.execute(
            "DELETE FROM push_registrations WHERE (account_id,credential_id) != (?4,?5)
             AND ((platform=?1 AND environment=?2 AND token_hex=?3)
                OR (account_id=?4 AND device_id=?6))",
            params![
                input.platform,
                input.environment,
                token,
                account.account_id,
                owner.credential_id,
                input.device_id
            ],
        )?;
        let same_destination = conn
            .query_row(
                "SELECT (token_hex,platform,environment) IS (?3,?4,?5) FROM push_registrations
                 WHERE account_id=?1 AND credential_id=?2",
                params![
                    account.account_id,
                    owner.credential_id,
                    token,
                    input.platform,
                    input.environment
                ],
                |r| r.get::<_, bool>(0),
            )
            .optional()?
            .unwrap_or(false);
        conn.execute(
            "INSERT INTO push_registrations(account_id,credential_id,device_id,platform,environment,
             token_hex,push_enabled,preview_mode,quiet_artifacts_muted,rotated_at,registered_at,
             sounds_enabled)
             VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?10,COALESCE(?13,1))
             ON CONFLICT(account_id,credential_id) DO UPDATE SET
             device_id=excluded.device_id,platform=excluded.platform,
             environment=excluded.environment,
             token_hex=excluded.token_hex,push_enabled=excluded.push_enabled,
             preview_mode=excluded.preview_mode,
             quiet_artifacts_muted=excluded.quiet_artifacts_muted,revoked_at=NULL,
             sounds_enabled=COALESCE(?13,push_registrations.sounds_enabled),
             rotated_at=CASE WHEN ?11 THEN rotated_at ELSE excluded.rotated_at END,
             registered_at=CASE WHEN ?11 AND NOT ?12 THEN registered_at
                ELSE excluded.registered_at END,
             last_apns_status=CASE WHEN ?11 THEN last_apns_status END,
             last_apns_reason=CASE WHEN ?11 THEN last_apns_reason END,
             last_apns_accepted_at=CASE WHEN ?11 THEN last_apns_accepted_at END",
            params![account.account_id,owner.credential_id,input.device_id,input.platform,
                input.environment,token,enabled,preview,quiet,
                OffsetDateTime::now_utc().unix_timestamp_nanos() as i64,same_destination,
                refreshed,input.sounds_enabled],
        )?;
        if !enabled {
            conn.execute(
                "DELETE FROM push_deliveries WHERE account_id=? AND credential_id=?",
                params![account.account_id, owner.credential_id],
            )?;
            conn.execute(
                "DELETE FROM push_clears WHERE account_id=? AND credential_id=?",
                params![account.account_id, owner.credential_id],
            )?;
        }
        Ok(StatusCode::NO_CONTENT.into_response())
    })
    .await
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Removal {
    device_id: Option<String>,
}

async fn remove(auth: Auth, Query(removal): Query<Removal>) -> Result<Response> {
    if removal
        .device_id
        .as_deref()
        .is_some_and(|id| id.trim().is_empty())
    {
        return Err(INVALID);
    }
    auth.run(move |conn, account, owner| {
        owner.require_owner()?;
        let args = params![account.account_id, owner.credential_id, removal.device_id];
        for table in ["push_active_reviews", "push_deliveries", "push_clears"] {
            conn.execute(
                &format!(
                    "DELETE FROM {table} WHERE account_id=?1 AND (credential_id=?2
                     OR credential_id IN (SELECT credential_id FROM push_registrations
                        WHERE account_id=?1 AND device_id=?3))"
                ),
                args,
            )?;
        }
        conn.execute(
            "DELETE FROM push_registrations WHERE account_id=?1
             AND (credential_id=?2 OR device_id=?3)",
            args,
        )?;
        Ok(StatusCode::NO_CONTENT.into_response())
    })
    .await
}

async fn review(auth: Auth, Json(input): Json<Value>) -> Result<Response> {
    auth.run(move |conn, account, owner| {
        owner.require_owner()?;
        match input.get("requestId") {
            Some(Value::Null) => conn.execute(
                "DELETE FROM push_active_reviews WHERE account_id=? AND credential_id=?",
                params![account.account_id, owner.credential_id],
            )?,
            Some(Value::String(rid)) if !rid.is_empty() => {
                let ttl = input["ttlSeconds"]
                    .as_u64()
                    .filter(|s| (1..=120).contains(s))
                    .ok_or(INVALID)?;
                conn.execute(
                    "INSERT INTO push_active_reviews VALUES (?,?,?,?)
                     ON CONFLICT(account_id,credential_id) DO UPDATE SET
                     request_id=excluded.request_id,lease_expires_at=excluded.lease_expires_at",
                    params![
                        account.account_id,
                        owner.credential_id,
                        rid,
                        expires_at(now(), ttl)?
                    ],
                )?
            }
            _ => return Err(INVALID),
        };
        Ok(StatusCode::NO_CONTENT.into_response())
    })
    .await
}

async fn status(auth: Auth) -> Result<Response> {
    let available = auth.db.provider.available();
    auth.run(move |conn, account, owner| {
        owner.require_owner()?;
        let (registered, enabled, accepted, status) = conn
            .query_row(
                "SELECT token_hex IS NOT NULL,push_enabled,last_apns_accepted_at,last_apns_status
             FROM push_registrations WHERE account_id=? AND credential_id=?",
                params![account.account_id, owner.credential_id],
                |r| {
                    Ok((
                        r.get::<_, bool>(0)?,
                        r.get::<_, bool>(1)?,
                        r.get::<_, Option<i64>>(2)?,
                        r.get::<_, Option<u16>>(3)?,
                    ))
                },
            )
            .optional()?
            .unwrap_or_default();
        let provider = match (available, status) {
            (false, _) => "disabled",
            (true, Some(410)) => "unregistered",
            (true, Some(code)) if code != 200 => "failed",
            _ => "configured",
        };
        Ok(
            Json(json!({"pushAvailable":available,"providerStatus":provider,
            "registered":registered,"pushEnabled":enabled,
            "lastApnsAcceptedAt":accepted.map(timestamp).transpose()?,
            "lastApnsStatus":status.filter(|code| *code != 0)}))
            .into_response(),
        )
    })
    .await
}

pub(super) fn enqueue(
    conn: &Connection,
    account: &str,
    rid: &str,
    seq: i64,
    artifact: bool,
) -> Result<()> {
    conn.execute(
        "DELETE FROM push_clears WHERE account_id=?1 AND request_id=?2",
        params![account, rid],
    )?;
    conn.execute(
        "INSERT INTO push_deliveries
         SELECT account_id, credential_id, ?2, ?3,
            CASE WHEN c.expires_at_ms > ?6 THEN ?6 + 20000 ELSE 0 END
         FROM push_registrations p LEFT JOIN live_sync_connections c USING(account_id,credential_id)
         WHERE account_id=?1 AND push_enabled AND token_hex IS NOT NULL AND revoked_at IS NULL
         AND NOT (?5 AND quiet_artifacts_muted)
         AND NOT EXISTS (SELECT 1 FROM push_active_reviews a WHERE a.account_id=?1
            AND a.credential_id=p.credential_id AND a.request_id=?2 AND a.lease_expires_at>?4)",
        params![account, rid, seq, now(), artifact, events::now_ms()],
    )?;
    Ok(())
}

pub(super) fn enqueue_clear(
    conn: &Connection,
    request: &meatbox_core::DecisionRequest,
    seq: i64,
    exclude: Option<&str>,
) -> Result<()> {
    conn.execute(
        "INSERT OR REPLACE INTO push_clears
         SELECT p.account_id,p.credential_id,?2,?3,?4,?5
         FROM push_registrations p JOIN credentials c USING(account_id,credential_id)
         WHERE p.account_id=?1 AND p.push_enabled AND p.token_hex IS NOT NULL
         AND p.revoked_at IS NULL AND c.revoked_at IS NULL
         AND (c.expires_at IS NULL OR c.expires_at>?6)
         AND NOT (?7 AND p.quiet_artifacts_muted)
         AND (?8 IS NULL OR p.credential_id!=?8)",
        params![
            request.authority.recipient_id.as_str(),
            request.identity.request_id.as_str(),
            request.revision.revision,
            seq,
            request.revision.updated_at.to_string(),
            now(),
            matches!(
                request.interaction,
                meatbox_core::InteractionSpec::Artifact(_)
            ),
            exclude
        ],
    )?;
    Ok(())
}

struct Claim {
    db: App,
    key: (String, String),
}

impl Claim {
    fn take(db: &App, credential_id: &str, request_id: &str) -> Option<Self> {
        let key = (credential_id.to_owned(), request_id.to_owned());
        let mut pushes = db.pushes.lock().unwrap_or_else(PoisonError::into_inner);
        pushes.insert(key.clone()).then(|| Self {
            db: db.clone(),
            key,
        })
    }
}

impl Drop for Claim {
    fn drop(&mut self) {
        let mut pushes = self
            .db
            .pushes
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        pushes.remove(&self.key);
    }
}

const ALERT_TEXT_LIMIT: usize = 160;
const IOS_ALERT_SOUND: &str = "paper.caf";
const MACOS_ALERT_SOUND: &str = "paper.aiff";

fn notification_copy(presentation: &meatbox_core::Presentation, artifact: bool) -> Value {
    fn normalized(text: &str) -> Option<String> {
        let words = text.split_whitespace().collect::<Vec<_>>().join(" ");
        (!words.is_empty()).then_some(words)
    }

    fn clipped(text: String) -> String {
        if text.chars().nth(ALERT_TEXT_LIMIT).is_none() {
            return text;
        }
        let prefix: String = text.chars().take(ALERT_TEXT_LIMIT - 1).collect();
        format!("{}…", prefix.trim_end())
    }

    let project = normalized(&presentation.project_display).unwrap_or_else(|| "Meatbox".into());
    let subject = normalized(&presentation.question)
        .or_else(|| presentation.title.as_deref().and_then(normalized));
    let detail = presentation
        .lead
        .as_deref()
        .and_then(normalized)
        .or_else(|| presentation.summary.as_deref().and_then(normalized));
    let body = match (subject, detail) {
        (Some(question), Some(lead)) if question != lead => format!("{question} {lead}"),
        (Some(text), _) | (None, Some(text)) => text,
        (None, None) if artifact => "New update ready".into(),
        (None, None) => "New decision waiting".into(),
    };
    json!({"title": clipped(project), "body": clipped(body)})
}

fn job(
    conn: &Connection,
    account: &Account,
    credential_id: &str,
    request_id: &str,
    seq: i64,
) -> Result<Option<Notification>> {
    let mut statement = conn.prepare(
        "SELECT p.platform,p.environment,p.token_hex,p.rotated_at,p.registered_at,
         r.current_revision,r.updated_at,r.artifact,
         (SELECT count(*) FROM actionable_requests WHERE account_id=?1),
         a.request_json->'$.presentation',
         CAST(strftime('%s',a.request_json->>'$.revision.expiresAt') AS INTEGER),p.sounds_enabled
         FROM push_registrations p JOIN credentials c USING(account_id,credential_id)
         JOIN notifiable_requests r USING(account_id)
         JOIN active_requests a USING(account_id,request_id,current_revision)
         WHERE p.account_id=?1 AND p.credential_id=?2 AND r.request_id=?3
         AND c.revoked_at IS NULL AND (c.expires_at IS NULL OR c.expires_at>?4)
         AND p.revoked_at IS NULL AND p.push_enabled AND p.token_hex IS NOT NULL
         AND NOT (r.artifact AND p.quiet_artifacts_muted)
         AND NOT EXISTS (SELECT 1 FROM push_active_reviews v WHERE v.account_id=?1
            AND v.credential_id=?2 AND v.request_id=?3 AND v.lease_expires_at>?4)",
    )?;
    let mut rows = statement.query(params![
        account.account_id,
        credential_id,
        request_id,
        now()
    ])?;
    let Some(r) = rows.next()? else {
        return Ok(None);
    };
    let presentation = serde_json::from_str(&r.get::<_, String>(9)?)?;
    let alert = notification_copy(&presentation, r.get(7)?);
    let mut aps = json!({"alert":alert,"badge":r.get::<_,i64>(8)?,"interruption-level":"active"});
    let platform: String = r.get(0)?;
    if platform == "ios" {
        aps["mutable-content"] = json!(1);
    }
    if r.get::<_, bool>(11)? {
        aps["sound"] = json!(if platform == "macos" {
            MACOS_ALERT_SOUND
        } else {
            IOS_ALERT_SOUND
        });
    }
    Ok(Some(Notification {
        kind: PushKind::Alert,
        platform,
        environment: r.get(1)?,
        token_hex: r.get(2)?,
        rotated_at: r.get(3)?,
        registered_at: r.get(4)?,
        payload: json!({"aps":aps,"accountId":account.account_id,
            "requestId":request_id,"revision":r.get::<_,u32>(5)?,"eventSeq":seq,
            "updatedAt":r.get::<_,String>(6)?}),
        request_id: request_id.to_owned(),
        expires_at: r.get(10)?,
        credential_id: credential_id.to_owned(),
        event_seq: seq,
    }))
}

fn clear_job(
    conn: &Connection,
    account: &Account,
    credential_id: &str,
    request_id: &str,
    revision: u32,
    seq: i64,
    updated_at: &str,
) -> Result<Option<Notification>> {
    let row = conn
        .query_row(
            "SELECT p.platform,p.environment,p.token_hex,p.rotated_at,p.registered_at
             FROM push_registrations p JOIN credentials c USING(account_id,credential_id)
             WHERE p.account_id=?1 AND p.credential_id=?2 AND p.push_enabled
             AND p.token_hex IS NOT NULL AND p.revoked_at IS NULL
             AND c.revoked_at IS NULL AND (c.expires_at IS NULL OR c.expires_at>?3)
             AND NOT EXISTS (SELECT 1 FROM notifiable_requests r
                WHERE r.account_id=?1 AND r.request_id=?4)
             AND NOT EXISTS (SELECT 1 FROM notification_intents n WHERE n.request_id=?4)",
            params![account.account_id, credential_id, now(), request_id],
            |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, i64>(3)?,
                    r.get::<_, i64>(4)?,
                ))
            },
        )
        .optional()?;
    let Some((platform, environment, token_hex, rotated_at, registered_at)) = row else {
        return Ok(None);
    };
    let badge: i64 = conn.query_row(
        "SELECT count(*) FROM actionable_requests WHERE account_id=?",
        [account.account_id.as_str()],
        |r| r.get(0),
    )?;
    Ok(Some(Notification {
        kind: PushKind::Clear,
        platform,
        environment,
        token_hex,
        request_id: request_id.to_owned(),
        payload: json!({"aps":{"badge":badge,"content-available":1},
            "accountId":account.account_id,"requestId":request_id,"revision":revision,
            "eventSeq":seq,"updatedAt":updated_at}),
        expires_at: None,
        credential_id: credential_id.to_owned(),
        rotated_at,
        registered_at,
        event_seq: seq,
    }))
}

fn expire_due(conn: &Connection, account: &Account) -> Result<Option<i64>> {
    let at = inbox::clock()?;
    let mut next = None;
    let rows = conn
        .prepare(
            "SELECT request_json FROM active_requests
             WHERE account_id=?1 AND published
             AND request_json->>'$.revision.state' IN ('open','waitingForReply')
             AND request_json->>'$.revision.expiresAt' IS NOT NULL",
        )?
        .query_map([account.account_id.as_str()], |row| row.get::<_, String>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    for raw in rows {
        let mut request: meatbox_core::DecisionRequest = serde_json::from_str(&raw)?;
        let end: meatbox_core::Timestamp = request.revision.expires_at.ok_or(INTERNAL)?;
        if at >= end {
            request.revision.state = meatbox_core::RequestState::Expired;
            request.outcome = Some(meatbox_core::TerminalOutcome::Expired);
            request.revision.updated_at = at.max(request.revision.updated_at);
            events::retire(conn, request.identity.request_id.as_str(), None)?;
            inbox::save_settlement(conn, &request, None)?;
        } else {
            let wait_ms =
                ((end.unix_nanos() - at.unix_nanos() + 999_999) / 1_000_000).max(1) as u64;
            let wake = events::now_ms().saturating_add(wait_ms as i64);
            next = Some(next.map_or(wake, |old: i64| old.min(wake)));
        }
    }
    Ok(next)
}

async fn claim(db: &App) -> Result<(Vec<(Notification, Claim)>, Option<i64>)> {
    let pushes = db.clone();
    db.clone()
        .transaction(Access::Write, move |conn, account| {
            let mut claimed = Vec::new();
            let expiry_wakeup = expire_due(conn, account)?;
            let now = events::now_ms();
            let delivery_earliest = conn.query_row(
                "SELECT min(not_before_ms) FROM push_deliveries
                 WHERE account_id=? AND not_before_ms>?",
                params![account.account_id, now],
                |r| r.get(0),
            )?;
            let mut statement = conn.prepare(
                "SELECT credential_id,request_id,event_seq FROM push_deliveries
                 WHERE account_id=? AND not_before_ms<=? ORDER BY rowid",
            )?;
            let queued = statement
                .query_map(params![account.account_id, now], |r| {
                    Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get(2)?))
                })?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            for (credential_id, request_id, seq) in queued {
                let Some(claim) = Claim::take(&pushes, &credential_id, &request_id) else {
                    continue;
                };
                match job(conn, account, &credential_id, &request_id, seq)? {
                    Some(job) => claimed.push((job, claim)),
                    None => dequeue(conn, &account.account_id, &credential_id, &request_id, seq)?,
                }
            }
            let mut statement = conn.prepare(
                "SELECT credential_id,request_id,revision,event_seq,updated_at FROM push_clears
                 WHERE account_id=?1 ORDER BY rowid",
            )?;
            let clears = statement
                .query_map([account.account_id.as_str()], |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, u32>(2)?,
                        r.get::<_, i64>(3)?,
                        r.get::<_, String>(4)?,
                    ))
                })?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            for (credential_id, request_id, revision, seq, updated_at) in clears {
                let Some(claim) = Claim::take(&pushes, &credential_id, &request_id) else {
                    continue;
                };
                match clear_job(
                    conn,
                    account,
                    &credential_id,
                    &request_id,
                    revision,
                    seq,
                    &updated_at,
                )? {
                    Some(job) => claimed.push((job, claim)),
                    None => {
                        dequeue_clear(conn, &account.account_id, &credential_id, &request_id, seq)?
                    }
                }
            }
            let earliest = match (expiry_wakeup, delivery_earliest) {
                (Some(left), Some(right)) => Some(left.min(right)),
                (Some(value), None) | (None, Some(value)) => Some(value),
                (None, None) => None,
            };
            Ok(((claimed, earliest), true))
        })
        .await
}

fn dequeue(conn: &Connection, account: &str, credential: &str, rid: &str, seq: i64) -> Result<()> {
    conn.execute(
        "DELETE FROM push_deliveries WHERE account_id=? AND credential_id=? AND request_id=?
         AND event_seq=?",
        params![account, credential, rid, seq],
    )?;
    Ok(())
}

fn dequeue_clear(
    conn: &Connection,
    account: &str,
    credential: &str,
    rid: &str,
    seq: i64,
) -> Result<()> {
    conn.execute(
        "DELETE FROM push_clears WHERE account_id=? AND credential_id=? AND request_id=?
         AND event_seq=?",
        params![account, credential, rid, seq],
    )?;
    Ok(())
}

async fn deliver(db: App, job: Notification, claim: Claim) -> Result<()> {
    let (status, reason, unregistered_at) = match db.provider.send(&job).await {
        Delivery::Disabled => (None, None, None),
        Delivery::Unavailable => (Some(0), None, None),
        Delivery::Response {
            status,
            reason,
            timestamp_ms,
        } => (
            Some(status.as_u16()),
            (status != StatusCode::OK).then_some(reason).flatten(),
            (status == StatusCode::GONE)
                .then_some(timestamp_ms)
                .flatten(),
        ),
    };
    let claim = db
        .transaction(Access::Write, move |conn, account| {
            let account = &account.account_id;
            match job.kind {
                PushKind::Alert => dequeue(
                    conn,
                    account,
                    &job.credential_id,
                    &job.request_id,
                    job.event_seq,
                )?,
                PushKind::Clear => dequeue_clear(
                    conn,
                    account,
                    &job.credential_id,
                    &job.request_id,
                    job.event_seq,
                )?,
            }
            if let Some(status) = status {
                conn.execute(
                    "UPDATE push_registrations SET last_apns_status=?1,last_apns_reason=?8,
                 last_apns_accepted_at=CASE WHEN ?1=200 THEN ?2 ELSE last_apns_accepted_at END,
                 token_hex=CASE WHEN ?1!=410 THEN token_hex END,
                 push_enabled=CASE WHEN ?1=410 THEN 0 ELSE push_enabled END,
                 revoked_at=CASE WHEN ?1=410 THEN ?2 END
                 WHERE account_id=?3 AND credential_id=?4 AND rotated_at=?5
                 AND (?1!=410 OR (?6 IS NULL AND registered_at=?7)
                    OR registered_at/1000000<=?6)
                 AND (?1=410 OR (token_hex IS NOT NULL AND revoked_at IS NULL))",
                    params![
                        status,
                        now(),
                        account,
                        job.credential_id,
                        job.rotated_at,
                        unregistered_at,
                        job.registered_at,
                        reason
                    ],
                )?;
            }
            Ok((claim, true))
        })
        .await?;
    drop(claim);
    Ok(())
}

async fn wait_for_push(changed: impl Future<Output = ()>, expiry: Option<i64>) {
    if let Some(at) = expiry {
        let _ = tokio::time::timeout(
            sync::remaining(at).min(Duration::from_secs(86_400)),
            changed,
        )
        .await;
    } else {
        changed.await;
    }
}

async fn drain(db: &App) -> Result<Option<i64>> {
    let mut sends = FuturesUnordered::new();
    loop {
        let changed = db.changed.notified();
        tokio::pin!(changed);
        changed.as_mut().enable();
        let (jobs, expiry) = claim(db).await?;
        for (job, claim) in jobs {
            sends.push(deliver(db.clone(), job, claim));
        }
        if sends.is_empty() {
            return Ok(expiry);
        }
        tokio::select! {
            Some(sent) = sends.next() => sent?,
            () = wait_for_push(changed, expiry) => {}
        }
    }
}

pub(super) async fn dispatch(db: App) {
    loop {
        let notified = db.changed.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        if db.stopping.load(std::sync::atomic::Ordering::Acquire) {
            return;
        }
        let expiry = drain(&db).await.unwrap_or_else(|error| {
            eprintln!("Push delivery: {}", error.1);
            None
        });
        wait_for_push(notified, expiry).await;
    }
}

impl Service {
    pub async fn dispatch_pending_pushes(&self) -> std::result::Result<(), ServiceError> {
        drain(&self.db)
            .await
            .map(|_| ())
            .map_err(|error| error.1.into())
    }
}

#[test]
fn notification_copy_table() {
    let exact = "🌲".repeat(160);
    let long = "🌲".repeat(161);
    let clipped = format!("{}…", "🌲".repeat(159));
    let accents = "e\u{301}".repeat(79);
    let escaped = "\"\\\u{1}";
    let rows = [
        (
            json!({"projectDisplay":"  Field\u{a0} Notes ", "question":" Ship\n now? ",
            "title":"Ignored","lead":" After\t review ","summary":"Later"}),
            false,
            "Field Notes",
            "Ship now? After review",
        ),
        (
            json!({"projectDisplay":" ", "question":"\t", "title":" Go? ",
            "lead":"\n", "summary":" Today "}),
            false,
            "Meatbox",
            "Go? Today",
        ),
        (
            json!({"projectDisplay":"App", "question":"A B", "lead":" A\nB ", "summary":"C"}),
            false,
            "App",
            "A B",
        ),
        (
            json!({"projectDisplay":"App", "question":"é", "lead":"e\u{301}"}),
            false,
            "App",
            "é e\u{301}",
        ),
        (
            json!({"projectDisplay":"App", "question":"", "summary":"Only detail"}),
            true,
            "App",
            "Only detail",
        ),
        (
            json!({"projectDisplay":"", "question":""}),
            false,
            "Meatbox",
            "New decision waiting",
        ),
        (
            json!({"projectDisplay":"", "question":" "}),
            true,
            "Meatbox",
            "New update ready",
        ),
        (
            json!({"projectDisplay":exact, "question":exact}),
            false,
            &exact,
            &exact,
        ),
        (
            json!({"projectDisplay":long, "question":long}),
            false,
            &clipped,
            &clipped,
        ),
        (
            json!({"projectDisplay":"App", "question":accents, "lead":"xy"}),
            false,
            "App",
            &format!("{accents}…"),
        ),
        (
            json!({"projectDisplay":"App", "question":"Ship?", "lead":long}),
            false,
            "App",
            &format!("Ship? {}…", "🌲".repeat(153)),
        ),
        (
            json!({"projectDisplay":escaped, "question":escaped}),
            false,
            escaped,
            escaped,
        ),
    ];
    for (input, artifact, title, body) in rows {
        let presentation = serde_json::from_value(input).unwrap();
        assert_eq!(
            notification_copy(&presentation, artifact),
            json!({"title":title,"body":body})
        );
    }
}
