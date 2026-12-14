use super::*;
use axum::routing::put;
use futures_util::future::BoxFuture;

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
    Response(StatusCode),
    Unregistered { timestamp_ms: Option<i64> },
    Unavailable,
}

pub struct Notification {
    pub platform: String,
    pub environment: String,
    pub token_hex: String,
    pub request_id: String,
    pub payload: Value,
    pub(crate) credential_id: String,
    pub(crate) rotated_at: i64,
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
        let enabled = input.push_enabled.unwrap_or(true);
        conn.execute(
            "DELETE FROM push_registrations WHERE platform=? AND environment=? AND token_hex=?
             AND (account_id,credential_id) != (?,?)",
            params![
                input.platform,
                input.environment,
                token,
                account.account_id,
                owner.credential_id
            ],
        )?;
        conn.execute(
            "INSERT INTO push_registrations(account_id,credential_id,device_id,platform,environment,
             token_hex,push_enabled,preview_mode,quiet_artifacts_muted,rotated_at)
             VALUES (?,?,?,?,?,?,?,?,?,?)
             ON CONFLICT(account_id,credential_id) DO UPDATE SET
             device_id=excluded.device_id,platform=excluded.platform,
             environment=excluded.environment,
             token_hex=excluded.token_hex,push_enabled=excluded.push_enabled,
             preview_mode=excluded.preview_mode,
             quiet_artifacts_muted=excluded.quiet_artifacts_muted,
             rotated_at=CASE WHEN (token_hex,platform,environment)
                IS (excluded.token_hex,excluded.platform,excluded.environment)
                THEN rotated_at ELSE excluded.rotated_at END,revoked_at=NULL,
             last_apns_status=CASE WHEN token_hex=excluded.token_hex THEN last_apns_status END,
             last_apns_accepted_at=CASE WHEN token_hex=excluded.token_hex
                THEN last_apns_accepted_at END",
            params![account.account_id,owner.credential_id,input.device_id,input.platform,
                input.environment,token,enabled,preview,input.quiet_artifacts_muted.unwrap_or(true),
                OffsetDateTime::now_utc().unix_timestamp_nanos() as i64],
        )?;
        if !enabled {
            conn.execute(
                "DELETE FROM push_deliveries WHERE account_id=? AND credential_id=?",
                params![account.account_id, owner.credential_id],
            )?;
        }
        Ok(StatusCode::NO_CONTENT.into_response())
    })
    .await
}

async fn remove(auth: Auth) -> Result<Response> {
    auth.run(|conn, account, owner| {
        owner.require_owner()?;
        for table in ["push_registrations", "push_active_reviews"] {
            conn.execute(
                &format!("DELETE FROM {table} WHERE account_id=? AND credential_id=?"),
                params![account.account_id, owner.credential_id],
            )?;
        }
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
        "INSERT INTO push_deliveries
         SELECT account_id, credential_id, ?2, ?3 FROM push_registrations p
         WHERE account_id=?1 AND push_enabled AND token_hex IS NOT NULL AND revoked_at IS NULL
         AND NOT (?5 AND quiet_artifacts_muted)
         AND NOT EXISTS (SELECT 1 FROM push_active_reviews a WHERE a.account_id=?1
            AND a.credential_id=p.credential_id AND a.request_id=?2 AND a.lease_expires_at>?4)",
        params![account, rid, seq, now(), artifact],
    )?;
    Ok(())
}

fn claim(conn: &Connection, account: &Account) -> Result<Option<Notification>> {
    loop {
        let next = conn
            .query_row(
                "SELECT credential_id,request_id,event_seq FROM push_deliveries
                 ORDER BY rowid LIMIT 1",
                [],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, i64>(2)?,
                    ))
                },
            )
            .optional()?;
        let Some((credential_id, request_id, seq)) = next else {
            return Ok(None);
        };
        let job = conn
            .query_row(
                "SELECT p.platform,p.environment,p.token_hex,p.rotated_at,r.current_revision,
             (SELECT count(*) FROM actionable_requests WHERE account_id=?1),p.preview_mode
             FROM push_registrations p JOIN credentials c USING(account_id,credential_id)
             JOIN notifiable_requests r USING(account_id)
             WHERE p.account_id=?1 AND p.credential_id=?2 AND r.request_id=?3
             AND c.revoked_at IS NULL AND (c.expires_at IS NULL OR c.expires_at>?4)
             AND p.revoked_at IS NULL AND p.push_enabled AND p.token_hex IS NOT NULL
             AND NOT (r.artifact AND p.quiet_artifacts_muted)
             AND NOT EXISTS (SELECT 1 FROM push_active_reviews a WHERE a.account_id=?1
                AND a.credential_id=?2 AND a.request_id=?3 AND a.lease_expires_at>?4)",
                params![account.account_id, credential_id, request_id, now()],
                |r| {
                    let mut alert = json!({"title":"Meatbox"});
                    if r.get::<_, String>(6)? == "generic" {
                        alert["body"] = json!("New decision waiting");
                    }
                    Ok(Notification {
                        platform: r.get(0)?,
                        environment: r.get(1)?,
                        token_hex: r.get(2)?,
                        rotated_at: r.get(3)?,
                        payload: json!({"aps":{"alert":alert,"badge":r.get::<_,i64>(5)?,
                        "interruption-level":"active"},"accountId":account.account_id,
                        "requestId":request_id,"revision":r.get::<_,u32>(4)?,"eventSeq":seq}),
                        request_id: request_id.clone(),
                        credential_id: credential_id.clone(),
                        event_seq: seq,
                    })
                },
            )
            .optional()?;
        if job.is_some() {
            return Ok(job);
        }
        dequeue(conn, &account.account_id, &credential_id, &request_id, seq)?;
    }
}

fn dequeue(conn: &Connection, account: &str, credential: &str, rid: &str, seq: i64) -> Result<()> {
    conn.execute(
        "DELETE FROM push_deliveries WHERE account_id=? AND credential_id=? AND request_id=?
         AND event_seq=?",
        params![account, credential, rid, seq],
    )?;
    Ok(())
}

async fn drain(db: &App) -> Result<()> {
    while let Some(job) = db
        .clone()
        .transaction(Access::Write, |conn, account| {
            Ok((claim(conn, account)?, true))
        })
        .await?
    {
        let (status, unregistered_at) = match db.provider.send(&job).await {
            Delivery::Disabled => (None, None),
            Delivery::Unavailable => (Some(0), None),
            Delivery::Response(code) => (Some(code.as_u16()), None),
            Delivery::Unregistered { timestamp_ms } => (Some(410), timestamp_ms),
        };
        db.clone()
            .transaction(Access::Write, move |conn, account| {
                let account = &account.account_id;
                dequeue(
                    conn,
                    account,
                    &job.credential_id,
                    &job.request_id,
                    job.event_seq,
                )?;
                if let Some(status) = status {
                    conn.execute(
                        "UPDATE push_registrations SET last_apns_status=?1,
                 last_apns_accepted_at=CASE WHEN ?1=200 THEN ?2 ELSE last_apns_accepted_at END,
                 token_hex=CASE WHEN ?1!=410 THEN token_hex END,
                 push_enabled=CASE WHEN ?1=410 THEN 0 ELSE push_enabled END,
                 revoked_at=CASE WHEN ?1=410 THEN ?2 END
                 WHERE account_id=?3 AND credential_id=?4 AND rotated_at=?5
                 AND (?6 IS NULL OR rotated_at/1000000<=?6)",
                        params![
                            status,
                            now(),
                            account,
                            job.credential_id,
                            job.rotated_at,
                            unregistered_at
                        ],
                    )?;
                }
                Ok(((), true))
            })
            .await?;
    }
    Ok(())
}

pub(super) async fn dispatch(db: App) {
    loop {
        let notified = db.changed.notified();
        if let Err(error) = drain(&db).await {
            eprintln!("Push delivery: {}", error.1);
        }
        notified.await;
    }
}

impl Service {
    pub async fn dispatch_pending_pushes(&self) -> std::result::Result<(), ServiceError> {
        drain(&self.db).await.map_err(|error| error.1.into())
    }
}
