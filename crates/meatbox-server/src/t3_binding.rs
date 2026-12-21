use super::*;
use meatbox_core::{RequestState, ThreadUrl};
use meatbox_harness::{owner_for, webhook_task};
use t3_client::{Client, RECONNECT};

pub(super) fn routes() -> Router<App> {
    Router::new()
        .route("/v1/t3/return-route", post(connect))
        .route("/v1/t3/return-route/status", post(status))
        .route("/v1/t3/return-route/challenge", post(challenge))
}

async fn status(auth: Auth, Json(args): Json<Value>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        let project = field(&args, "projectId")?;
        caller.project(project)?;
        let conversation = field(&args, "conversationId")?;
        let mut ready = ready(
            conn,
            account,
            caller,
            conversation,
            field(&args, "verifiedConversationLink")?,
            project,
            args["t3ProjectId"].as_str(),
        )?;
        if let Some(url) = args["webhookUrl"].as_str() {
            let proposed = webhook::validate(url, account.webhooks)?;
            ready = ready
                && conn.query_row(
                    "SELECT EXISTS(SELECT 1 FROM conversation_routes WHERE account_id=?
                    AND conversation_id=? AND webhook_url=?)",
                    params![account.account_id, conversation, proposed],
                    |r| r.get(0),
                )?;
        }
        Ok(Json(json!({"routeReady":ready})).into_response())
    })
    .await
}

pub(super) fn ready(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    conversation: &str,
    link: &str,
    project: &str,
    t3_project: Option<&str>,
) -> Result<bool> {
    let bound = conn
        .prepare(
            "SELECT c.owner_consumer_id,i.installation_id FROM conversation_routes c
        JOIN t3_return_bindings b USING(account_id,conversation_id,route_version)
        JOIN t3_installations i USING(account_id,installation_id)
        JOIN t3_installation_projects p USING(account_id,installation_id,t3_project_id)
        JOIN credentials a ON a.account_id=i.account_id AND a.credential_id=i.credential_id
        WHERE c.account_id=?1 AND c.conversation_id=?2 AND c.credential_id=?3
        AND c.verified_conversation_link=?4
        AND p.project_id=?5 AND (?6 IS NULL OR p.t3_project_id=?6)
        AND i.revoked_at IS NULL AND a.revoked_at IS NULL
        AND (a.expires_at IS NULL OR a.expires_at>?7)",
        )?
        .query_map(
            params![
                account.account_id,
                conversation,
                caller.credential_id,
                link,
                project,
                t3_project,
                now()
            ],
            |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
        )?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(bound
        .iter()
        .any(|(owner, installation)| owns(owner, link, installation)))
}

pub(super) fn mcp_owner(installation: &str, link: &str) -> String {
    format!("t3-mcp-{}", digest(format!("{installation}:{link}")))
}

pub(super) fn owns(owner: &str, link: &str, installation: &str) -> bool {
    owner == owner_for(link).as_str() || owner == mcp_owner(installation, link)
}

async fn connect(auth: Auth, Json(args): Json<Value>) -> Result<Response> {
    rest(auth, args, false).await
}

async fn challenge(auth: Auth, Json(args): Json<Value>) -> Result<Response> {
    rest(auth, args, true).await
}

async fn rest(auth: Auth, args: Value, challenge: bool) -> Result<Response> {
    tokio::task::spawn_blocking(move || {
        let value = execute(&auth.db, &auth.headers, &args, false, challenge)?;
        let mut response = Json(value).into_response();
        response
            .headers_mut()
            .insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
        auth.db.run(Access::Read, |conn, account| {
            account.add_headers(conn, &auth.origin, &mut response)?;
            Ok((response, false))
        })
    })
    .await
    .map_err(|_| INTERNAL)?
}

#[derive(PartialEq)]
struct Scope {
    request: String,
    revision: u32,
    version: u32,
    installation: String,
    environment: String,
    project: String,
    conversation: String,
    thread: String,
    link: String,
    owner: String,
    publisher: String,
    meatbox_project: String,
}

fn field<'a>(v: &'a Value, key: &str) -> Result<&'a str> {
    v[key]
        .as_str()
        .filter(|s| !s.trim().is_empty())
        .ok_or(INVALID)
}

fn scope(conn: &Connection, account: &Account, caller: &Credential, args: &Value) -> Result<Scope> {
    let request = field(args, "requestId")?;
    let r = inbox::load(conn, account, caller, request)?;
    let publisher = r.authority.publisher_id.as_str();
    if caller.require_owner().is_err() {
        caller.operation("route")?;
        if publisher != caller.credential_id {
            return Err(FORBIDDEN);
        }
    }
    let ctx = &args["context"];
    let environment = field(ctx, "environmentId")?;
    let thread = field(ctx, "threadId")?;
    let link = ThreadUrl::t3_route(environment, thread).ok_or(INVALID)?;
    if r.return_route.verified_conversation_link.as_ref() != Some(&link)
        || args["revision"] != r.revision.revision
        || r.revision.state != RequestState::Staged
    {
        return Err(FORBIDDEN);
    }
    inbox::check_expiry(&r)?;
    let meatbox_project = r.identity.project_id.as_str();
    let (installation, project): (String, String) = conn
        .query_row(
            "SELECT i.installation_id,p.t3_project_id FROM t3_installations i
        JOIN t3_installation_projects p USING(account_id,installation_id)
        JOIN credentials a ON a.credential_id=i.credential_id AND a.account_id=i.account_id
        JOIN requests o ON o.account_id=i.account_id AND o.request_id=?1
        LEFT JOIN t3_installation_requests q ON q.installation_id=i.installation_id
        AND q.request_id=?1
        WHERE i.account_id=?2 AND i.environment_id=?3 AND i.revoked_at IS NULL
        AND a.revoked_at IS NULL AND (a.expires_at IS NULL OR a.expires_at>?4)
        AND p.project_id=?5 AND p.t3_project_id=coalesce(?6,q.t3_project_id,o.t3_project_id,
            (SELECT CASE WHEN count(*)=1 THEN max(u.t3_project_id) END
            FROM t3_installation_projects u WHERE u.account_id=i.account_id
            AND u.installation_id=i.installation_id AND u.project_id=?5))
        AND (q.t3_project_id IS NULL OR q.t3_project_id=p.t3_project_id)
        AND (o.t3_project_id IS NULL OR o.t3_project_id=p.t3_project_id)
        AND EXISTS(SELECT 1 FROM conversation_routes c WHERE c.account_id=?2
            AND c.conversation_id=?8 AND c.credential_id=?7 AND c.route_version=?9)
        AND (i.credential_id=?7 OR NOT EXISTS(SELECT 1 FROM t3_installations
        WHERE credential_id=?7))",
            params![
                request,
                account.account_id,
                environment,
                now(),
                meatbox_project,
                ctx["projectId"].as_str(),
                publisher,
                r.identity.conversation_id.as_str(),
                r.return_route.route_revision
            ],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?
        .ok_or(FORBIDDEN)?;
    let owner = r.return_route.owner_consumer_id.as_str();
    if !owns(owner, &link, &installation) {
        return Err(FORBIDDEN);
    }
    Ok(Scope {
        request: request.into(),
        revision: r.revision.revision,
        version: r.return_route.route_revision,
        installation,
        environment: environment.into(),
        project,
        thread: thread.into(),
        link,
        owner: owner.into(),
        conversation: r.identity.conversation_id.as_str().into(),
        publisher: publisher.into(),
        meatbox_project: meatbox_project.into(),
    })
}

pub(super) fn digest(value: impl AsRef<[u8]>) -> String {
    hex::encode(Sha256::digest(value))
}

fn verification(nonce: &str, expires: i64) -> Result<Value> {
    Ok(json!({"title":"Meatbox return verification",
        "prompt":format!("Meatbox return verification {nonce}"),
        "schedule":{"type":"once","runAt":timestamp(expires)?},
        "bindToCurrentThread":true,"freshSession":false,"enabled":false,"sendMode":"queue",
        "clientRequestId":format!("meatbox-bind-{}",digest(nonce))}))
}

pub(super) fn issue(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    args: &Value,
) -> Result<Value> {
    let s = scope(conn, account, caller, args)?;
    let nonce = B64.encode(random::<32>()?);
    let expires = now() + 600;
    conn.execute(
        "INSERT INTO t3_binding_challenges VALUES(?,?,?,?,?,?,?,?,?,?,NULL,NULL,NULL)",
        params![
            account.account_id,
            digest(&nonce),
            s.installation,
            s.publisher,
            s.project,
            s.conversation,
            s.request,
            s.revision,
            s.version,
            expires
        ],
    )?;
    Ok(json!({"nonce":nonce,"schedule_task":verification(&nonce,expires)?}))
}

fn expiry(conn: &Connection, account: &Account, s: &Scope, nonce: &str) -> Result<i64> {
    conn.query_row(
        "SELECT expires_at FROM t3_binding_challenges WHERE account_id=?
        AND challenge_digest=? AND installation_id=? AND credential_id=? AND t3_project_id=?
        AND conversation_id=? AND request_id=? AND revision=? AND expected_route_version=?
        AND consumed_at IS NULL AND expires_at>?",
        params![
            account.account_id,
            digest(nonce),
            s.installation,
            s.publisher,
            s.project,
            s.conversation,
            s.request,
            s.revision,
            s.version,
            now()
        ],
        |r| r.get(0),
    )
    .optional()?
    .ok_or(FORBIDDEN)
}

fn created_by(id: &str, key: &str) -> bool {
    matches!(id.split(':').collect::<Vec<_>>().as_slice(),
        ["scheduled-task","command","mcp",namespace,"schedule-task",component]
        if !namespace.is_empty() && *component==key)
}

fn relay(url: &str, task: &str, policy: Webhooks) -> Result<()> {
    let parsed = url::Url::parse(&webhook::validate(url, policy)?).map_err(|_| INVALID)?;
    let local = policy == Webhooks::AllowPrivate
        && parsed.host().is_some_and(|host| match host {
            url::Host::Ipv4(ip) => ip.is_loopback(),
            url::Host::Ipv6(ip) => ip.is_loopback(),
            _ => false,
        });
    let encoded = meatbox_core::t3_segment(task).ok_or(INVALID)?;
    if (!local && parsed.origin().ascii_serialization() != "https://relay.t3.codes")
        || parsed.query().is_some()
        || !matches!(parsed.path().split('/').collect::<Vec<_>>().as_slice(),
            ["","v1","hooks",endpoint,id,token] if endpoint.len()==16
            && endpoint.bytes().all(|b|b.is_ascii_hexdigit()) && *id==encoded && !token.is_empty())
    {
        return Err(INVALID);
    }
    Ok(())
}

struct Proof {
    task: Value,
    modes: Option<Value>,
    age: Option<i64>,
    dedupe: bool,
}

impl Proof {
    fn renews(&self, conn: &Connection, account: &Account, s: &Scope, task: &str) -> Result<bool> {
        let modes = self.modes.as_ref().unwrap_or(&Value::Null);
        Ok(conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM conversation_routes c
            JOIN t3_return_bindings b USING(account_id,conversation_id,route_version)
            WHERE c.account_id=?1 AND c.conversation_id=?2 AND (b.installation_id IS NOT ?3
            OR b.t3_project_id IS NOT ?4 OR b.thread_id IS NOT ?5 OR b.task_id IS NOT ?6
            OR b.runtime_mode IS NOT ?7 OR b.interaction_mode IS NOT ?8
            OR b.max_delivery_age_minutes IS NOT ?9 OR b.dedupe_verified IS NOT ?10))",
            params![
                account.account_id,
                s.conversation,
                s.installation,
                s.project,
                s.thread,
                task,
                modes["runtimeMode"].as_str(),
                modes["interactionMode"].as_str(),
                self.age,
                self.dedupe
            ],
            |r| r.get(0),
        )?)
    }

    fn save(
        &self,
        conn: &Connection,
        account: &Account,
        s: &Scope,
        version: i64,
        task: &str,
        fingerprint: &str,
    ) -> Result<()> {
        let modes = self.modes.as_ref().unwrap_or(&Value::Null);
        conn.execute(
            "INSERT INTO t3_return_bindings VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(account_id,conversation_id,route_version) DO NOTHING",
            params![
                account.account_id,
                s.conversation,
                version,
                s.installation,
                s.project,
                s.thread,
                task,
                fingerprint,
                modes["runtimeMode"].as_str(),
                modes["interactionMode"].as_str(),
                self.age,
                self.dedupe
            ],
        )?;
        if self.renews(conn, account, s, task)? {
            return Err(FORBIDDEN);
        }
        conn.execute(
            "UPDATE delivery_events SET last_error=NULL,next_retry_at=0 WHERE account_id=?
            AND conversation_id=? AND delivery IN ('saved','transportAccepted')
            AND last_error='t3_setup_required'",
            params![account.account_id, s.conversation],
        )?;
        if self.modes.is_none() {
            let mut stable = json!({});
            for key in [
                "prompt",
                "schedule",
                "projectId",
                "boundThreadId",
                "enabled",
                "sendMode",
            ] {
                stable[key] = self.task[key].clone();
            }
            conn.execute(
                "INSERT INTO t3_scheduled_tasks VALUES(?1,?2,?3)
                ON CONFLICT(installation_id,task_id) DO UPDATE
                SET expected_json=excluded.expected_json WHERE ?4",
                params![s.installation, task, stable.to_string(), self.dedupe],
            )?;
        }
        Ok(())
    }
}

fn bound(conn: &Connection, account: &Account, s: &Scope, task: &str) -> Result<bool> {
    Ok(conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM conversation_routes c
        JOIN t3_return_bindings b USING(account_id,conversation_id,route_version)
        WHERE c.account_id=? AND c.conversation_id=? AND c.route_version=?
        AND c.verified_conversation_link=? AND b.installation_id=? AND b.t3_project_id=?
        AND b.thread_id=? AND b.task_id=?)",
        params![
            account.account_id,
            s.conversation,
            s.version,
            s.link,
            s.installation,
            s.project,
            s.thread,
            task
        ],
        |r| r.get(0),
    )?)
}

fn settle(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    s: &Scope,
    replay: &inbox::Replay,
    version: i64,
) -> Result<Value> {
    let mut result = if caller.credential_id == s.publisher {
        inbox::publish_request(
            conn,
            account,
            caller,
            s.request.clone(),
            json!({"revision":s.revision}),
            None,
        )?
    } else {
        inbox::receipt(&inbox::load(conn, account, caller, &s.request)?)
    };
    result["routeRevision"] = json!(version);
    replay.save(conn, &s.meatbox_project, result)
}

fn verify(s: &Scope, expected: &Value, task: Value, client: Option<&mut Client>) -> Result<Proof> {
    if task["projectId"] != s.project
        || task["boundThreadId"] != s.thread
        || task["enabled"] != expected["enabled"]
        || task["prompt"] != expected["prompt"]
        || task["freshSession"] != false
        || task["sendMode"] != "queue"
        || !task["blockedByPolicy"].is_null()
    {
        return Err(FORBIDDEN);
    }
    let schedule = &task["schedule"];
    if expected["enabled"] == true {
        if schedule["type"] != "webhook"
            || schedule["dedupe"] != expected["schedule"]["dedupe"]
            || !schedule["signature"].is_null()
            || !(schedule["filters"].is_null() || schedule["filters"] == json!([]))
            || !matches!(task["webhookSignature"].as_str(), None | Some("none"))
        {
            return Err(FORBIDDEN);
        }
        let age = schedule["maxDeliveryAgeMinutes"]
            .as_i64()
            .filter(|m| (1..=1440).contains(m));
        return Ok(Proof {
            task,
            modes: None,
            age,
            dedupe: client.is_some(),
        });
    }
    if !created_by(
        field(&task, "scheduledTaskId")?,
        field(expected, "clientRequestId")?,
    ) || task["title"] != expected["title"]
        || schedule["type"] != "once"
        || OffsetDateTime::parse(field(schedule, "runAt")?, &Rfc3339).map_err(|_| INVALID)?
            != OffsetDateTime::parse(field(&expected["schedule"], "runAt")?, &Rfc3339)
                .map_err(|_| INVALID)?
        || task["lastRunStatus"] != "never"
        || task.get("nextRunAt") != Some(&Value::Null)
        || task["lastRunQueued"] == true
    {
        return Err(FORBIDDEN);
    }
    let modes = client
        .ok_or(RECONNECT)?
        .thread(field(&task, "boundThreadId")?, &s.project)?;
    Ok(Proof {
        task,
        modes: Some(modes),
        age: None,
        dedupe: false,
    })
}

pub(super) fn execute(
    db: &App,
    headers: &HeaderMap,
    args: &Value,
    mcp: bool,
    challenge: bool,
) -> Result<Value> {
    let authenticate = |conn: &Connection, account: &Account| {
        if mcp {
            let caller = credentials::verify(conn, account, headers)?;
            let (_, environment) = t3_installations::identity(conn, &caller)?.ok_or(FORBIDDEN)?;
            if args["context"]["environmentId"] != environment {
                return Err(FORBIDDEN);
            }
            Ok(caller)
        } else {
            credentials::authenticate(conn, account, headers)
        }
    };
    if challenge {
        return db.run(Access::Write, |conn, account| {
            Ok((
                issue(conn, account, &authenticate(conn, account)?, args)?,
                true,
            ))
        });
    }
    let rid = field(args, "requestId")?;
    let task_id = field(args, "scheduledTaskId")?;
    let nonce = args["nonce"].as_str();
    let transport = if nonce.is_some() {
        "outboundConsumer"
    } else {
        "webhook"
    };
    if args.get("transport").is_some_and(|v| v != transport) {
        return Err(INVALID);
    }
    let key = digest(json!([rid, args["revision"], task_id, nonce]).to_string());
    let (s, expected, replayed) = db.run(Access::Write, |conn, account| {
        let caller = authenticate(conn, account)?;
        let replay = inbox::Replay::new(account, &caller, "connect_return_route", &key, args)?;
        if let Some(mut r) = replay.read(conn, "replayed")? {
            inbox::ensure_links(&mut r, &account.account_id)?;
            return Ok(((None, Value::Null, Some(r)), false));
        }
        let s = scope(conn, account, &caller, args)?;
        if nonce.is_none() && args.get("webhookUrl").is_none() && bound(conn, account, &s, task_id)?
        {
            let version = i64::from(s.version);
            let result = settle(conn, account, &caller, &s, &replay, version)?;
            return Ok(((None, Value::Null, Some(result)), true));
        }
        let expected = if let Some(nonce) = nonce {
            if args.get("webhookUrl").is_some() {
                return Err(INVALID);
            }
            verification(nonce, expiry(conn, account, &s, nonce)?)?
        } else {
            relay(field(args, "webhookUrl")?, task_id, account.webhooks)?;
            webhook_task(&account.account_id, &s.link)
        };
        Ok(((Some(s), expected, None), false))
    })?;
    if let Some(result) = replayed {
        return Ok(result);
    }
    let s = s.ok_or(INTERNAL)?;
    let mut client = (db.t3)(&db.account.account_id)
        .map_err(|_| RECONNECT)?
        .map(|grant| Client::open(grant, &s.environment, None))
        .transpose()?;
    let task = if let Some(client) = client.as_mut() {
        client.task(task_id)?
    } else {
        if nonce.is_some() {
            return Err(RECONNECT);
        }
        let mut declared = expected.clone();
        declared["projectId"] = json!(s.project);
        declared["boundThreadId"] = json!(s.thread);
        declared["scheduledTaskId"] = json!(task_id);
        declared
    };
    let proof = verify(&s, &expected, task, client.as_mut())?;
    let fingerprint = digest(meatbox_core::canonical_json(&proof.task));
    let result = db.run(Access::Write, |conn, account| {
        let caller = authenticate(conn, account)?;
        let replay = inbox::Replay::new(account, &caller, "connect_return_route", &key, args)?;
        if let Some(mut r) = replay.read(conn, "replayed")? {
            inbox::ensure_links(&mut r, &account.account_id)?;
            return Ok((r, false));
        }
        if scope(conn, account, &caller, args)? != s {
            return Err(FORBIDDEN);
        }
        if let Some(nonce) = nonce {
            expiry(conn, account, &s, nonce)?;
            let consumed = conn.execute(
                "UPDATE t3_binding_challenges SET consumed_at=?1,
                cleanup_task_id=?2,cleanup_fingerprint=?3
                WHERE account_id=?4 AND challenge_digest=?5
                AND consumed_at IS NULL AND expires_at>?1",
                params![
                    now(),
                    task_id,
                    fingerprint,
                    account.account_id,
                    digest(nonce)
                ],
            )?;
            if consumed != 1 {
                return Err(FORBIDDEN);
            }
        }
        let mut route = json!({"ownerConsumerId":s.owner,
            "verifiedConversationLink":s.link,"transport":transport,
            "handoff":proof.renews(conn, account, &s, task_id)?});
        if nonce.is_none() {
            route["webhookUrl"] = args["webhookUrl"].clone();
        }
        let registered =
            events::route(conn, account, &caller, &s.conversation, &route, true, None)?;
        let version = i64::from(registered.route_revision);
        proof.save(conn, account, &s, version, task_id, &fingerprint)?;
        Ok((settle(conn, account, &caller, &s, &replay, version)?, true))
    })?;
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn schedule_task_command_identity() {
        let key = "meatbox-bind-abc";
        for (id, ok) in [
            (
                "scheduled-task:command:mcp:provider%3Asession:schedule-task:meatbox-bind-abc",
                true,
            ),
            (
                "scheduled-task:command:mcp:other:schedule-task:edited",
                false,
            ),
            (
                "scheduled-task:command:mcp:other:other:meatbox-bind-abc",
                false,
            ),
            (
                "scheduled-task:command:mcp::schedule-task:meatbox-bind-abc",
                false,
            ),
            (
                "scheduled-task:command:mcp:x:schedule-task:meatbox-bind-abc:1",
                false,
            ),
        ] {
            assert_eq!(created_by(id, key), ok);
        }
    }
}
