use super::*;
use axum::{extract::Query, routing::put};
use meatbox_core::{DecisionRequest, EventAcknowledgement, EventEnvelope, ReturnRoute, Transport};
use tokio::time::{timeout_at, Duration, Instant};

pub(super) fn routes() -> Router<App> {
    Router::new()
        .route("/v1/events", get(list))
        .route("/v1/events/{event_id}", get(detail))
        .route("/v1/events/pull", post(pull))
        .route("/v1/events/{event_id}/ack", post(ack))
        .route("/v1/events/{event_id}/renew", post(renew))
        .route("/v1/events/{event_id}/nack", post(nack))
        .route("/v1/conversations/{conversation_id}/route", put(register))
}

pub(super) fn get_event(conn: &Connection, eid: &str) -> Result<Value> {
    let raw: String = conn
        .query_row(
            "SELECT event_json FROM envelopes WHERE event_id=?",
            [eid],
            |r| r.get(0),
        )
        .optional()?
        .ok_or(MISSING)?;
    Ok(serde_json::from_str(&raw)?)
}

pub(super) fn delta(conn: &Connection, eid: &str) -> Result<()> {
    conn.execute(
        "INSERT INTO cursor_log(account_id,change_json)
            SELECT account_id,json_object('deliveryState',json_object(
            'eventId',event_id,'delivery',delivery))
            FROM delivery_events WHERE event_id=?",
        [eid],
    )?;
    Ok(())
}

pub(super) fn insert(
    conn: &Connection,
    r: &DecisionRequest,
    eid: &str,
    payload: &Value,
    previous: Option<&str>,
) -> Result<()> {
    if conn.execute(
        "INSERT INTO
            delivery_events(event_id,account_id,request_id,owner_consumer_id,
            credential_id,conversation_id,supersedes_event_id,payload_json)
            SELECT
            ?,account_id,?,owner_consumer_id,credential_id,conversation_id,?,?
            FROM conversation_routes WHERE account_id=? AND conversation_id=?",
        params![
            eid,
            r.identity.request_id.as_str(),
            previous,
            payload.to_string(),
            r.authority.recipient_id.as_str(),
            r.identity.conversation_id.as_str()
        ],
    )? != 1
    {
        return Err(INTERNAL);
    }
    delta(conn, eid)
}

pub(super) fn retire(conn: &Connection, rid: &str, previous: Option<&str>) -> Result<()> {
    let mut stmt = conn.prepare(
        "UPDATE delivery_events SET delivery='retired',lease_until=NULL,lease_id=NULL
        WHERE request_id=?1 AND (?2 IS NULL OR event_id=?2)
        AND delivery IN ('saved','transportAccepted') RETURNING event_id",
    )?;
    let ids = stmt
        .query_map(params![rid, previous], |r| r.get(0))?
        .collect::<rusqlite::Result<Vec<String>>>()?;
    for eid in ids {
        delta(conn, &eid)?
    }
    Ok(())
}

fn authorize(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    eid: &str,
    read: bool,
) -> Result<Value> {
    let (credential, project): (String, String) = conn
        .query_row(
            "SELECT credential_id,project_id FROM envelopes WHERE account_id=? AND
            event_id=?",
            params![account.account_id, eid],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?
        .ok_or(MISSING)?;
    caller.project(&project)?;
    if credential != caller.credential_id && !(read && caller.require_owner().is_ok()) {
        return Err(Error::new(
            StatusCode::FORBIDDEN,
            "consumer_ownership_mismatch",
        ));
    }
    get_event(conn, eid)
}

pub(super) fn detail_for(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    eid: &str,
    rid: Option<&str>,
) -> Result<Value> {
    let mut event = authorize(conn, account, caller, eid, true)?;
    let (hold, message, run): (Option<String>, Option<String>, Option<String>) = conn
        .query_row(
            "SELECT coalesce(a.hold_reason,CASE
        WHEN e.last_error IN ('t3_setup_required','t3_reconnect')
        THEN e.last_error END),a.message_id,a.run_id FROM delivery_events e
        LEFT JOIN t3_delivery_attempts a USING(account_id,event_id)
        WHERE e.account_id=?1 AND e.event_id=?2 AND (?3 IS NULL OR e.request_id=?3)",
            params![account.account_id, eid, rid],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()?
        .ok_or(FORBIDDEN)?;
    if hold.is_some() || message.is_some() || run.is_some() {
        event["holdReason"] = json!(hold);
        event["messageId"] = json!(message);
        event["runId"] = json!(run);
    }
    Ok(event)
}

async fn detail(auth: Auth, Path(eid): Path<String>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        Ok(Json(detail_for(conn, account, caller, &eid, None)?).into_response())
    })
    .await
}

#[derive(Clone, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
struct Filter {
    state: Option<String>,
    conversation_id: Option<String>,
    request_id: Option<String>,
    project_id: Option<String>,
    owner_consumer_id: Option<String>,
    limit: Option<u32>,
    wait_seconds: Option<u64>,
    lease_seconds: Option<u64>,
    workflow_answers: Option<bool>,
}
async fn list(auth: Auth, Query(filter): Query<Filter>) -> Result<Response> {
    poll(auth, filter, false).await
}
async fn pull(auth: Auth, Json(filter): Json<Filter>) -> Result<Response> {
    poll(auth, filter, true).await
}

const MATCHING: &str = "FROM envelopes WHERE account_id=?1
    AND (?2 OR credential_id=?3) AND (?4 OR project_id IN (SELECT value FROM json_each(?5)))
    AND (?6 IS NULL OR conversation_id=?6) AND (?7 IS NULL OR request_id=?7)
    AND (?8 IS NULL OR owner_consumer_id=?8) AND (?9 IS NULL OR project_id=?9)
    AND (NOT ?14
        OR (json_extract(payload_json,'$.kind')='answer'
            AND event_id IN (SELECT outcome_event_id FROM requests))
        OR event_id IN (SELECT question_event_id FROM clarifications
            JOIN requests USING(request_id)
            JOIN conversation_routes USING(account_id,conversation_id)
            WHERE reply_json IS NULL AND accepts_questions))
    AND (delivery=?10 OR (?10='pending' AND delivery IN ('saved','transportAccepted')))";

#[derive(Clone)]
struct Polled {
    empty: bool,
    lease_expires: Option<i64>,
}

pub(super) fn now_ms() -> i64 {
    let at = OffsetDateTime::now_utc();
    at.unix_timestamp() * 1000 + i64::from(at.millisecond())
}

fn lease_end(start_ms: i64, seconds: u64) -> Result<i64> {
    let span = seconds
        .checked_mul(1000)
        .and_then(|ms| i64::try_from(ms).ok())
        .filter(|ms| *ms > 0)
        .ok_or(INVALID)?;
    let end = start_ms.checked_add(span).ok_or(INVALID)?;
    lease_timestamp(end)?;
    Ok(end)
}

fn lease_timestamp(ms: i64) -> Result<String> {
    OffsetDateTime::from_unix_timestamp_nanos(i128::from(ms) * 1_000_000)
        .map_err(|_| INVALID)?
        .format(&Rfc3339)
        .map_err(|_| INVALID)
}

fn wake(deadline: Instant, lease_expires: Option<i64>) -> Instant {
    lease_expires
        .and_then(|end| {
            let remaining = u64::try_from(end.saturating_sub(now_ms())).unwrap_or(0);
            Instant::now().checked_add(Duration::from_millis(remaining))
        })
        .map_or(deadline, |at| deadline.min(at))
}

fn grant(conn: &Connection, items: &mut [Value], seconds: u64) -> Result<()> {
    let until = lease_end(now_ms(), seconds)?;
    for event in items {
        let lease_id = id("lease")?;
        conn.execute(
            "UPDATE delivery_events SET lease_until=?,lease_id=? WHERE event_id=?",
            params![until, lease_id, event["eventId"].as_str()],
        )?;
        event["leaseUntil"] = json!(lease_timestamp(until)?);
        event["leaseId"] = json!(lease_id);
    }
    Ok(())
}

async fn poll(auth: Auth, filter: Filter, lease: bool) -> Result<Response> {
    let readable = match filter.state.as_deref() {
        None | Some("pending" | "saved" | "transportAccepted") => true,
        Some("acknowledged" | "retired") => !lease,
        Some(_) => false,
    };
    if !readable || filter.limit == Some(0) {
        return Err(INVALID);
    }
    let deadline = Instant::now()
        .checked_add(Duration::from_secs(filter.wait_seconds.unwrap_or(0)))
        .ok_or(INVALID)?;
    loop {
        let notified = auth.db.changed.notified();
        let f = filter.clone();
        let mut response = auth
            .clone()
            .run(move |conn, account, caller| {
                let state = f.state.as_deref().unwrap_or("pending");
                let at = now_ms();
                let args = params![
                    account.account_id,
                    !lease && caller.require_owner().is_ok(),
                    caller.credential_id,
                    caller.grants.allow_all_projects,
                    serde_json::to_string(&caller.grants.allowed_project_ids)?,
                    f.conversation_id,
                    f.request_id,
                    f.owner_consumer_id,
                    f.project_id,
                    state,
                    lease,
                    at,
                    f.limit.unwrap_or(50),
                    f.workflow_answers.unwrap_or(false)
                ];
                let mut items = sync::values(
                    conn,
                    &format!(
                        "SELECT event_json {MATCHING} AND (NOT ?11 OR lease_until IS NULL
                        OR lease_until<=?12) ORDER BY
                        ?14 AND json_extract(payload_json,'$.kind')='clarificationQuestion',
                        seq LIMIT ?13"
                    ),
                    args,
                )?;
                let lease_expires = conn.query_row(
                    &format!(
                        "SELECT min(lease_until) {MATCHING} AND ?11 AND lease_until>?12 AND ?13>0"
                    ),
                    args,
                    |r| r.get(0),
                )?;
                if lease {
                    grant(conn, &mut items, f.lease_seconds.unwrap_or(30))?;
                }
                let mut response = Json(json!({"events":items})).into_response();
                response.extensions_mut().insert(Polled {
                    empty: items.is_empty(),
                    lease_expires,
                });
                Ok(response)
            })
            .await?;
        let Some(polled) = response.extensions_mut().remove::<Polled>() else {
            return Ok(response);
        };
        if !polled.empty || Instant::now() >= deadline {
            return Ok(response);
        }
        let _ = timeout_at(wake(deadline, polled.lease_expires), notified).await;
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Lease {
    lease_id: String,
    lease_seconds: Option<u64>,
}

async fn ack(auth: Auth, Path(eid): Path<String>, Json(input): Json<Value>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        Ok(Json(acknowledge(conn, account, caller, &eid, input)?).into_response())
    })
    .await
}

pub(super) fn acknowledge(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    eid: &str,
    input: Value,
) -> Result<Value> {
    let event = authorize(conn, account, caller, eid, false)?;
    let mut input = input;
    let workflow = match caller.workflow(conn)? {
        Some(env) => {
            let proof = input.as_object_mut().ok_or(INVALID)?;
            let mut take = |key| proof.remove(key).ok_or(FORBIDDEN);
            Some((
                env,
                take("leaseId")?,
                take("routeRevision")?,
                take("workflowDelivery")?,
            ))
        }
        None => None,
    };
    let receipt: EventAcknowledgement =
        meatbox_core::decode_write(&input).map_err(Error::validation)?;
    if let Some((env, lease, revision, delivery)) = workflow {
        let current: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM delivery_events e
            JOIN conversation_routes c USING(account_id,conversation_id)
            JOIN requests r USING(account_id,request_id,conversation_id)
            WHERE e.event_id=? AND e.account_id=? AND e.lease_id=? AND e.lease_until>?
            AND c.route_version=? AND c.credential_id=? AND c.owner_consumer_id=?
            AND e.credential_id=c.credential_id AND e.owner_consumer_id=c.owner_consumer_id
            AND c.transport='outboundConsumer' AND r.publisher_id=c.credential_id
            AND (r.outcome_event_id=e.event_id
                OR (c.accepts_questions AND EXISTS(
                    SELECT 1 FROM clarifications cl
                    WHERE cl.question_event_id=e.event_id AND cl.request_id=r.request_id)))
            AND e.delivery IN ('saved','transportAccepted'))",
            params![
                eid,
                account.account_id,
                lease.as_str().ok_or(INVALID)?,
                now_ms(),
                revision.as_i64().ok_or(INVALID)?,
                caller.credential_id,
                format!("t3-workflow-{env}")
            ],
            |r| r.get(0),
        )?;
        if !current
            || input["eventId"] != eid
            || input["conversationId"] != event["conversationId"]
            || input["ownerConsumerId"] != event["ownerConsumerId"]
        {
            return Err(Error::new(StatusCode::CONFLICT, "stale_workflow_lease"));
        }
        if delivery == "buffered" {
            conn.execute("UPDATE delivery_events SET delivery='transportAccepted',lease_until=NULL,lease_id=NULL WHERE event_id=?",[eid])?;
            delta(conn, eid)?;
            return get_event(conn, eid);
        }
        if delivery != "delivered"
            && !(delivery == "confirmed" && event["delivery"] == "transportAccepted")
        {
            return Err(INVALID);
        }
    }
    let mut envelope: EventEnvelope = serde_json::from_value(event)?;
    envelope
        .acknowledge(&receipt)
        .map_err(|issue| Error(StatusCode::FORBIDDEN, issue.code, json!({"issues":[issue]})))?;
    if conn.execute(
        "UPDATE delivery_events SET delivery='acknowledged',lease_until=NULL,lease_id=NULL
            WHERE event_id=? AND delivery IN ('saved','transportAccepted')",
        [eid],
    )? != 0
    {
        delta(conn, eid)?
    }
    get_event(conn, eid)
}

async fn renew(auth: Auth, Path(eid): Path<String>, Json(lease): Json<Lease>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        authorize(conn, account, caller, &eid, false)?;
        let at = now_ms();
        let until = lease_end(at, lease.lease_seconds.unwrap_or(30))?;
        if conn.execute(
            "UPDATE delivery_events SET lease_until=? WHERE event_id=? AND lease_id=? AND
            lease_until>?",
            params![until, eid, lease.lease_id, at],
        )? != 1
        {
            return Err(Error::new(StatusCode::CONFLICT, "lease_expired"));
        }
        let mut event = get_event(conn, &eid)?;
        event["leaseUntil"] = json!(lease_timestamp(until)?);
        event["leaseId"] = json!(lease.lease_id);
        Ok(Json(event).into_response())
    })
    .await
}

async fn nack(auth: Auth, Path(eid): Path<String>, Json(lease): Json<Lease>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        authorize(conn, account, caller, &eid, false)?;
        if conn.execute(
            "UPDATE delivery_events SET lease_until=NULL,lease_id=NULL WHERE event_id=? AND
            lease_id=?",
            params![eid, lease.lease_id],
        )? != 1
        {
            return Err(Error::new(StatusCode::CONFLICT, "lease_expired"));
        }
        Ok(Json(get_event(conn, &eid)?).into_response())
    })
    .await
}

async fn register(
    auth: Auth,
    Path(cid): Path<String>,
    Json(input): Json<Value>,
) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        caller.operation("route")?;
        let route = route(conn, account, caller, &cid, &input, true, None)?;
        let mut result = json!(route);
        result["routeVersion"] = json!(route.route_revision);
        result["conversationId"] = json!(cid);
        Ok(Json(result).into_response())
    })
    .await
}

fn covers(
    conn: &Connection,
    account: &Account,
    credential: &str,
    cid: &str,
    new_project: Option<&str>,
) -> Result<()> {
    let covered: bool = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM credentials WHERE account_id=?1 AND credential_id=?2
        AND revoked_at IS NULL AND (expires_at IS NULL OR expires_at>?5)
        AND (allow_all_projects OR NOT EXISTS(
            SELECT project_id FROM requests WHERE account_id=?1 AND conversation_id=?3
            UNION SELECT ?4 WHERE ?4 IS NOT NULL
            EXCEPT SELECT project_id FROM credential_project_grants
            WHERE account_id=?1 AND credential_id=?2)))",
        params![account.account_id, credential, cid, new_project, now()],
        |r| r.get(0),
    )?;
    if covered {
        Ok(())
    } else {
        Err(FORBIDDEN)
    }
}

pub(super) fn consumer_active(
    conn: &Connection,
    account: &Account,
    cid: &str,
    new_project: Option<&str>,
) -> Result<()> {
    let credential: Option<String> = conn
        .query_row(
            "SELECT credential_id FROM conversation_routes WHERE account_id=? AND
            conversation_id=?",
            params![account.account_id, cid],
            |r| r.get(0),
        )
        .optional()?;
    credential.map_or(Ok(()), |credential| {
        covers(conn, account, &credential, cid, new_project)
    })
}

pub(super) fn workflow_route(
    conn: &Connection,
    caller: &Credential,
    cid: &str,
    input: &Value,
) -> Result<bool> {
    let owner = input["ownerConsumerId"].as_str().unwrap_or("");
    let Some(env) = caller.workflow(conn)? else {
        if cid.starts_with("t3-workflow-")
            || owner.starts_with("t3-workflow-")
            || ["t3Workflow", "workflow", "waitSchema", "runId", "waitName"]
                .iter()
                .any(|k| input.get(k).is_some())
        {
            return Err(FORBIDDEN);
        }
        return Ok(false);
    };
    let route: meatbox_harness::T3WorkflowRoute =
        serde_json::from_value(input["t3Workflow"].clone()).map_err(|_| FORBIDDEN)?;
    route.validate().map_err(|_| INVALID)?;
    if env != route.environment_id
        || cid != route.conversation().as_str()
        || owner != route.owner().as_str()
        || input["transport"] != "outboundConsumer"
        || input["waitSchema"] != json!(["requestId", "eventId"])
        || !input["verifiedConversationLink"].is_null()
        || !input["webhookUrl"].is_null()
        || input["handoff"] == true
    {
        return Err(FORBIDDEN);
    }
    Ok(route.accepts_questions)
}

pub(super) fn route(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    cid: &str,
    input: &Value,
    register: bool,
    new_project: Option<&str>,
) -> Result<ReturnRoute> {
    let accepts_questions = workflow_route(conn, caller, cid, input)?;
    cid.parse::<meatbox_core::ConversationId>()
        .map_err(|_| INVALID)?;
    let old = conn
        .query_row(
            "SELECT route_version,owner_consumer_id,credential_id,transport,
            verified_conversation_link,webhook_url,accepts_questions
            FROM conversation_routes WHERE account_id=? AND conversation_id=?",
            params![account.account_id, cid],
            |r| {
                Ok((
                    r.get::<_, u32>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, Option<String>>(4)?,
                    r.get::<_, Option<String>>(5)?,
                    r.get::<_, bool>(6)?,
                ))
            },
        )
        .optional()?;
    let mut version = 1;
    let mut credential = caller.credential_id.clone();
    let mut owner = input["ownerConsumerId"]
        .as_str()
        .unwrap_or(&credential)
        .to_owned();
    let mut transport = input["transport"].as_str().unwrap_or("pollOnly").to_owned();
    let mut link = input["verifiedConversationLink"]
        .as_str()
        .map(str::to_owned);
    let mut url = input["webhookUrl"]
        .as_str()
        .map(|target| webhook::validate(target, account.webhooks))
        .transpose()?;
    if transport == "t3Thread" {
        return Err(INVALID);
    }
    let handoff = input["handoff"] == true;
    if let Some((prior, consumer, principal, kind, verified, webhook, prior_accepts_questions)) =
        old
    {
        if principal != caller.credential_id && caller.require_owner().is_err() {
            return Err(FORBIDDEN);
        }
        credential = principal;
        if input.get("ownerConsumerId").is_none() {
            owner = consumer.clone()
        }
        if input.get("transport").is_none() {
            transport = kind.clone()
        }
        if link.is_none() {
            link = verified.clone()
        }
        if url.is_none() && transport == kind && owner == consumer {
            url = webhook.clone()
        }
        if owner != consumer && !(register && handoff) {
            return Err(FORBIDDEN);
        }
        if !handoff
            && owner == consumer
            && kind == transport
            && verified == link
            && webhook == url
            && prior_accepts_questions == accepts_questions
        {
            covers(conn, account, &credential, cid, new_project)?;
            return Ok(ReturnRoute {
                route_revision: prior,
                owner_consumer_id: consumer.parse().map_err(|_| INTERNAL)?,
                transport: serde_json::from_value(json!(kind))?,
                verified_conversation_link: verified,
            });
        }
        if !register {
            caller.operation("route")?;
            if kind != "pollOnly" {
                return Err(Error::new(StatusCode::CONFLICT, "route_conflict"));
            }
        }
        version = prior.checked_add(1).ok_or(INVALID)?;
    } else if handoff {
        return Err(MISSING);
    }
    if owner.starts_with("cred_") && owner != credential {
        if !(handoff && register) && caller.require_owner().is_err() {
            return Err(FORBIDDEN);
        }
        credential = conn
            .query_row(
                "SELECT credential_id FROM credentials WHERE account_id=?1 AND
            credential_id=?2 AND revoked_at IS NULL
            AND (expires_at IS NULL OR expires_at>?3)",
                params![account.account_id, owner, now()],
                |r| r.get(0),
            )
            .optional()?
            .ok_or(FORBIDDEN)?;
    }
    let route = ReturnRoute {
        route_revision: version,
        owner_consumer_id: owner.parse().map_err(|_| INVALID)?,
        transport: serde_json::from_value(json!(transport)).map_err(|_| INVALID)?,
        verified_conversation_link: link,
    };
    if owner.starts_with("t3-") && !owner.starts_with("t3-workflow-") {
        if let Some(link) = route.verified_conversation_link.as_deref() {
            let installation: Option<String> = conn
                .query_row(
                    "SELECT installation_id FROM t3_installations WHERE account_id=?
                    AND credential_id=?",
                    params![account.account_id, credential],
                    |r| r.get(0),
                )
                .optional()?;
            let scoped = installation.is_some_and(|i| t3_binding::mcp_owner(&i, link) == owner);
            if !meatbox_core::ThreadUrl::is_t3(link)
                || meatbox_harness::owner_for(link) != route.owner_consumer_id && !scoped
            {
                return Err(INVALID);
            }
        }
    }
    match (&route.transport, &url) {
        (Transport::T3Thread, _) => return Err(INVALID),
        (Transport::Webhook, Some(target)) => {
            webhook::validate(target, account.webhooks)?;
        }
        (Transport::Webhook, None) | (_, Some(_)) => return Err(INVALID),
        _ => {}
    }
    covers(conn, account, &credential, cid, new_project)?;
    conn.execute(
        "INSERT INTO conversation_routes VALUES (?,?,?,?,?,?,?,?,?)
            ON CONFLICT(account_id,conversation_id) DO UPDATE SET
            route_version=excluded.route_version,
            owner_consumer_id=excluded.owner_consumer_id,credential_id=excluded.credential_id,
            transport=excluded.transport,
            verified_conversation_link=excluded.verified_conversation_link,
            webhook_url=excluded.webhook_url,
            accepts_questions=excluded.accepts_questions",
        params![
            account.account_id,
            cid,
            version,
            owner,
            credential,
            transport,
            route.verified_conversation_link,
            url,
            accepts_questions
        ],
    )?;
    if version > 1 {
        conn.execute(
            "UPDATE t3_delivery_attempts SET hold_reason=coalesce(hold_reason,'route_changed')
            WHERE account_id=? AND conversation_id=? AND event_id IN
            (SELECT event_id FROM delivery_events WHERE delivery IN ('saved','transportAccepted'))",
            params![account.account_id, cid],
        )?;
        conn.execute(
            "UPDATE delivery_events SET
            owner_consumer_id=?,credential_id=?,lease_until=NULL,lease_id=NULL,
            next_retry_at=0,attempt_count=0,last_error=NULL
            WHERE account_id=? AND conversation_id=? AND delivery IN
            ('saved','transportAccepted')",
            params![owner, credential, account.account_id, cid],
        )?;
        for raw in sync::values(
            conn,
            "SELECT request_json FROM active_requests WHERE account_id=? AND
            conversation_id=?",
            params![account.account_id, cid],
        )? {
            let mut r: DecisionRequest = serde_json::from_value(raw)?;
            caller.project(r.identity.project_id.as_str())?;
            r.return_route = route.clone();
            inbox::save(conn, &r)?;
        }
    }
    Ok(route)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn elapsed_lease_wakes_immediately() {
        let deadline = Instant::now() + Duration::from_secs(60);
        assert!(wake(deadline, Some(now_ms() - 10)) <= Instant::now());
        assert!(wake(deadline, Some(i64::MIN)) <= Instant::now());
        assert_eq!(wake(deadline, Some(i64::MAX)), deadline);
        assert_eq!(wake(deadline, None), deadline);
    }
}
