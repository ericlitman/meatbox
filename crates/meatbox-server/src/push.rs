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
             rotated_at=excluded.rotated_at,revoked_at=NULL,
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
        conn.execute(
            "DELETE FROM push_registrations WHERE account_id=? AND credential_id=?",
            params![account.account_id, owner.credential_id],
        )?;
        Ok(StatusCode::NO_CONTENT.into_response())
    })
    .await
}

async fn review(auth: Auth, Json(input): Json<Value>) -> Result<Response> {
    auth.run(move |conn, account, owner| {
        owner.require_owner()?;
        let (rid, end) = match input.get("requestId") {
            Some(Value::Null) => (None, None),
            Some(Value::String(rid)) if !rid.is_empty() => {
                let ttl = input["ttlSeconds"]
                    .as_u64()
                    .filter(|s| (1..=120).contains(s))
                    .ok_or(INVALID)?;
                (Some(rid), Some(expires_at(now(), ttl)?))
            }
            _ => return Err(INVALID),
        };
        conn.execute(
            "UPDATE push_registrations SET active_request_id=?,active_lease_expires_at=?
             WHERE account_id=? AND credential_id=?",
            params![rid, end, account.account_id, owner.credential_id],
        )?;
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

pub(super) fn enqueue(conn: &Connection, account: &str, rid: &str, seq: i64) -> Result<()> {
    conn.execute(
        "INSERT INTO push_deliveries
         SELECT account_id, credential_id, ?2, ?3 FROM push_registrations
         WHERE account_id=?1 AND push_enabled AND token_hex IS NOT NULL AND revoked_at IS NULL
         AND (active_request_id IS NOT ?2 OR active_lease_expires_at<=?4)",
        params![account, rid, seq, now()],
    )?;
    Ok(())
}

fn claim(conn: &Connection, account: &Account) -> Result<Option<Notification>> {
    loop {
        let next = conn
            .query_row(
                "DELETE FROM push_deliveries WHERE rowid=(SELECT min(rowid) FROM push_deliveries)
             RETURNING credential_id,request_id,event_seq",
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
             JOIN actionable_requests r USING(account_id)
             WHERE p.account_id=?1 AND p.credential_id=?2 AND r.request_id=?3
             AND c.revoked_at IS NULL AND (c.expires_at IS NULL OR c.expires_at>?4)
             AND p.revoked_at IS NULL AND p.push_enabled AND p.token_hex IS NOT NULL
             AND (p.active_request_id IS NOT ?3 OR p.active_lease_expires_at<=?4)",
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
                    })
                },
            )
            .optional()?;
        if job.is_some() {
            return Ok(job);
        }
    }
}

async fn drain(db: &App) -> Result<()> {
    while let Some(job) = db
        .clone()
        .transaction(Access::Write, |conn, account| {
            Ok((claim(conn, account)?, true))
        })
        .await?
    {
        let status = match db.provider.send(&job).await {
            Delivery::Disabled => continue,
            Delivery::Unavailable => 0,
            Delivery::Response(code) => code.as_u16(),
        };
        db.clone()
            .transaction(Access::Write, move |conn, account| {
                conn.execute(
                    "UPDATE push_registrations SET last_apns_status=?1,
                 last_apns_accepted_at=CASE WHEN ?1=200 THEN ?2 ELSE last_apns_accepted_at END,
                 token_hex=CASE WHEN ?1!=410 THEN token_hex END,
                 push_enabled=CASE WHEN ?1=410 THEN 0 ELSE push_enabled END,
                 revoked_at=CASE WHEN ?1=410 THEN ?2 END
                 WHERE account_id=?3 AND credential_id=?4 AND rotated_at=?5",
                    params![
                        status,
                        now(),
                        account.account_id,
                        job.credential_id,
                        job.rotated_at
                    ],
                )?;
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
