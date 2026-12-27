use super::*;
use meatbox_core::{
    self as core,
    routing::{Project, Target},
    AnswerCorrection, AnswerRecord, AnswerSubmission, DecisionRequest, InteractionSpec,
    RequestState, TerminalOutcome, Timestamp,
};

pub(super) fn routes() -> Router<App> {
    Router::new()
        .route("/v1/requests", post(create).get(list))
        .route("/v1/requests/{id}", get(detail))
        .route("/v1/requests/{id}/publish", post(publish))
        .route("/v1/requests/{id}/revisions", get(revisions).post(revise))
        .route("/v1/requests/{id}/revisions/{rev}", get(revision))
        .route("/v1/requests/{id}/cancel", post(cancel))
        .route("/v1/requests/{id}/answer", post(answer))
        .route("/v1/requests/{id}/correct", post(correct))
        .route("/v1/requests/{id}/clarifications", post(ask))
        .route(
            "/v1/requests/{id}/clarifications/{event}/reply",
            post(reply),
        )
        .route("/v1/search", get(search))
}

impl Credential {
    pub fn project(&self, project: &str) -> Result<()> {
        if self.grants.allow_all_projects
            || self.grants.allowed_project_ids.iter().any(|p| p == project)
        {
            Ok(())
        } else {
            Err(FORBIDDEN)
        }
    }

    pub fn operation(&self, kind: &str) -> Result<()> {
        if self
            .grants
            .allowed_operations
            .iter()
            .any(|op| op == "*" || op == kind || (op == "publish" && kind != "route"))
        {
            Ok(())
        } else {
            Err(FORBIDDEN)
        }
    }

    pub fn sees_unpublished(&self, publisher_id: &str) -> bool {
        self.credential_id == publisher_id || self.require_owner().is_ok()
    }

    fn publisher(&self, r: &DecisionRequest) -> Result<()> {
        if self.credential_id != r.authority.publisher_id.as_str() {
            return Err(FORBIDDEN);
        }
        self.operation(json!(r.interaction)["kind"].as_str().ok_or(INVALID)?)
    }
}

pub(super) fn resolve(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    input: &Value,
    kind: &str,
) -> Result<Project> {
    let directory = projects::directory(conn, account, &Grants::owner())?;
    let sources = match input.get("provenance") {
        Some(v) if v.is_array() => serde_json::from_value(v.clone()).map_err(|_| INVALID)?,
        Some(v) if v.get("sources").is_some() => {
            serde_json::from_value(v["sources"].clone()).map_err(|_| INVALID)?
        }
        _ => Vec::new(),
    };
    let resolution = directory
        .resolve(
            Target {
                explicit: input["explicitProject"].as_str(),
                project: input["project"].as_str(),
                sources: &sources,
                permission: kind == "permission",
                ..Default::default()
            },
            |pid| caller.project(pid).is_ok(),
        )
        .map_err(|e| {
            Error(
                if e.code == "project_forbidden" {
                    StatusCode::FORBIDDEN
                } else {
                    StatusCode::BAD_REQUEST
                },
                e.code,
                json!(e),
            )
        })?;
    directory
        .projects
        .into_iter()
        .find(|p| p.project_id == resolution.project_id)
        .ok_or(MISSING)
}

pub(super) fn clock() -> Result<Timestamp> {
    OffsetDateTime::now_utc()
        .format(&Rfc3339)
        .map_err(|_| INTERNAL)?
        .parse()
        .map_err(|_| INTERNAL)
}

pub(super) fn load(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    rid: &str,
) -> Result<DecisionRequest> {
    Ok(load_with_publication(conn, account, caller, rid)?.0)
}

pub(super) fn load_with_publication(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    rid: &str,
) -> Result<(DecisionRequest, bool)> {
    let (request, published) = find(conn, account, rid)?;
    caller.project(request.identity.project_id.as_str())?;
    visible(caller, request, published)
}

pub(super) fn load_without_project_check(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    rid: &str,
) -> Result<DecisionRequest> {
    let (request, published) = find(conn, account, rid)?;
    Ok(visible(caller, request, published)?.0)
}

fn find(conn: &Connection, account: &Account, rid: &str) -> Result<(DecisionRequest, bool)> {
    let (raw, published): (String, bool) = conn
        .query_row(
            "SELECT request_json,published FROM active_requests
            WHERE account_id=? AND request_id=?",
            params![account.account_id, rid],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?
        .ok_or(MISSING)?;
    Ok((serde_json::from_str(&raw)?, published))
}

fn visible(
    caller: &Credential,
    request: DecisionRequest,
    published: bool,
) -> Result<(DecisionRequest, bool)> {
    if !published && !caller.sees_unpublished(request.authority.publisher_id.as_str()) {
        return Err(MISSING);
    }
    Ok((request, published))
}

pub(super) fn t3_origin(conn: &Connection, account: &Account, rid: &str) -> Result<Option<String>> {
    Ok(conn.query_row(
        "SELECT coalesce(q.t3_project_id,o.t3_project_id) FROM requests o
        LEFT JOIN t3_installation_requests q USING(request_id)
        WHERE o.account_id=? AND o.request_id=?",
        params![account.account_id, rid],
        |r| r.get(0),
    )?)
}

fn conflict(code: &'static str, request: &DecisionRequest) -> Error {
    Error(
        StatusCode::CONFLICT,
        code,
        json!({"currentRevision":request.revision.revision}),
    )
}

pub(super) fn revision_number(value: &Value) -> Result<u32> {
    value
        .as_u64()
        .and_then(|v| v.try_into().ok())
        .ok_or(INVALID)
}

fn check_expiry(r: &DecisionRequest) -> Result<()> {
    let at = clock()?;
    if r.revision.expires_at.is_some_and(|end| at >= end) {
        return Err(conflict("expired", r));
    }
    Ok(())
}

fn check_revision(r: &DecisionRequest, revision: u32) -> Result<()> {
    if revision != r.revision.revision {
        return Err(conflict("stale_revision", r));
    }
    if r.revision.state == RequestState::Expired {
        return Err(conflict("expired", r));
    }
    if r.revision.state.is_terminal() {
        return Err(conflict("already_terminal", r));
    }
    check_expiry(r)
}

pub(super) fn check_staged(r: &DecisionRequest, revision: u32) -> Result<()> {
    check_revision(r, revision)?;
    if r.revision.state != RequestState::Staged {
        return Err(conflict("not_staged", r));
    }
    Ok(())
}

fn check_request(rid: &str, body: &core::RequestId) -> Result<()> {
    if body.as_str() != rid {
        return Err(Error::new(StatusCode::BAD_REQUEST, "request_mismatch"));
    }
    Ok(())
}

pub(super) struct Replay<'a> {
    account: &'a str,
    caller: &'a Credential,
    scope: &'a str,
    operation: &'a str,
    key: &'a str,
    digest: Vec<u8>,
}
impl<'a> Replay<'a> {
    pub(super) fn new(
        account: &'a Account,
        caller: &'a Credential,
        operation: &'a str,
        key: &'a str,
        input: &Value,
    ) -> Result<Self> {
        key.parse::<core::IdempotencyKey>().map_err(|_| INVALID)?;
        Ok(Self {
            account: &account.account_id,
            caller,
            scope: &caller.credential_id,
            operation,
            key,
            digest: Sha256::digest(core::canonical_json(input)).to_vec(),
        })
    }
    fn owner(
        account: &'a Account,
        caller: &'a Credential,
        operation: &'a str,
        key: &'a str,
        input: &Value,
    ) -> Result<Self> {
        Ok(Self {
            scope: "owner",
            ..Self::new(account, caller, operation, key, input)?
        })
    }
    pub(super) fn read(&self, conn: &Connection, flag: &str) -> Result<Option<Value>> {
        let found = conn
            .query_row(
                "SELECT project_id,digest,result_json FROM idempotency_keys WHERE
            account_id=? AND caller_scope=? AND operation_kind=? AND idempotency_key=?",
                params![self.account, self.scope, self.operation, self.key],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, Vec<u8>>(1)?,
                        r.get::<_, String>(2)?,
                    ))
                },
            )
            .optional()?;
        let Some((project, digest, raw)) = found else {
            return Ok(None);
        };
        if self.digest != digest {
            return Err(Error::new(StatusCode::CONFLICT, "idempotency_key_conflict"));
        }
        self.caller.project(&project)?;
        let mut data: Value = serde_json::from_str(&raw)?;
        data[flag] = json!(true);
        Ok(Some(data))
    }
    pub(super) fn save(&self, conn: &Connection, project: &str, result: Value) -> Result<Value> {
        conn.execute(
            "INSERT INTO idempotency_keys VALUES (?,?,?,?,?,?,?)",
            params![
                self.account,
                project,
                self.scope,
                self.operation,
                self.key,
                self.digest,
                result.to_string()
            ],
        )?;
        Ok(result)
    }
}

fn published_state(kind: &Value) -> RequestState {
    if kind == "artifact" {
        RequestState::Reference
    } else {
        RequestState::Open
    }
}

fn inherit_thread_url(presentation: &mut Value, link: &Value) {
    if presentation.is_object() && presentation["threadUrl"].is_null() && !link.is_null() {
        presentation["threadUrl"] = link.clone();
    }
}

fn build(mut raw: Value, input: &Value, at: Timestamp) -> Result<DecisionRequest> {
    let mut presentation = input["presentation"].clone();
    if presentation.is_object() {
        presentation["projectDisplay"] = raw["presentation"]["projectDisplay"].clone();
        inherit_thread_url(&mut presentation, &raw["presentation"]["threadUrl"]);
    }
    raw["presentation"] = presentation;
    raw["interaction"] = input["interaction"].clone();
    raw["evidence"] = input["evidence"].clone();
    raw["requiredFeatures"] = input.get("requiredFeatures").cloned().unwrap_or(json!([]));
    raw["authority"]["kind"] = json!(match input["interaction"]["kind"].as_str() {
        Some("permission") => "explicitGrant",
        Some("artifact") => "informational",
        _ => "advisoryDecision",
    });
    raw["authority"]["explicitProjectConfirmed"] = json!(input["explicitProjectConfirmed"] == true);
    let revision = &mut raw["revision"];
    revision["updatedAt"] = json!(at);
    revision["contentDigest"] = input
        .get("contentDigest")
        .cloned()
        .unwrap_or_else(|| json!(format!("sha256:{}", "0".repeat(64))));
    for key in ["expiresAt", "changeSummary", "invalidatedIds"] {
        if let Some(value) = input.get(key).or_else(|| input["revision"].get(key)) {
            revision[key] = value.clone()
        }
    }
    let mut request: DecisionRequest = core::decode_write(&raw).map_err(Error::validation)?;
    if input.get("contentDigest").is_none() {
        if let Some(digest) = core::canonical_content_digest(&request) {
            request.revision.content_digest = digest;
        }
    }
    let issues = core::validate_publish(&json!(request), at);
    if !issues.is_empty() {
        return Err(Error::validation(issues));
    }
    Ok(request)
}

pub(super) fn save(conn: &Connection, r: &DecisionRequest) -> Result<Option<i64>> {
    let published: bool = conn.query_row(
        "INSERT INTO request_revisions(request_id,revision,request_json,published)
            VALUES (?,?,?,?)
            ON CONFLICT(request_id,revision) DO UPDATE SET
            request_json=excluded.request_json,
            published=request_revisions.published OR excluded.published
            RETURNING published",
        params![
            r.identity.request_id.as_str(),
            r.revision.revision,
            serde_json::to_string(r)?,
            matches!(
                r.revision.state,
                RequestState::Open | RequestState::Reference
            )
        ],
        |row| row.get(0),
    )?;
    if !notifies(r) {
        conn.execute(
            "DELETE FROM notification_intents WHERE request_id=?",
            [r.identity.request_id.as_str()],
        )?;
    }
    let rid = r.identity.request_id.as_str();
    conn.execute(
        "UPDATE requests SET updated_at_ns=? WHERE request_id=?",
        params![
            i64::try_from(r.revision.updated_at.unix_nanos()).map_err(|_| INVALID)?,
            rid
        ],
    )?;
    conn.execute("DELETE FROM requests_fts WHERE request_id=?", [rid])?;
    if published || r.revision.state == RequestState::Staged {
        index(conn, r)?;
    }
    if published {
        sync::log(
            conn,
            r.authority.recipient_id.as_str(),
            json!({"request":r}),
        )?;
    }
    Ok(published.then(|| conn.last_insert_rowid()))
}

fn words(value: &Value, out: &mut Vec<String>) {
    match value {
        Value::String(text) => out.push(text.clone()),
        Value::Array(items) => items.iter().for_each(|v| words(v, out)),
        Value::Object(fields) => fields.values().for_each(|v| words(v, out)),
        _ => {}
    }
}

fn index(conn: &Connection, r: &DecisionRequest) -> Result<()> {
    let rid = r.identity.request_id.as_str();
    let labels = r
        .evidence
        .attachments
        .iter()
        .filter_map(|a| a.label.as_deref())
        .collect::<Vec<_>>()
        .join(" ");
    let mut outcome = vec![];
    match &r.outcome {
        Some(TerminalOutcome::Answered(record)) => {
            outcome.push("answered".into());
            words(&json!(record.submission.answer), &mut outcome)
        }
        Some(other) => words(&json!(other), &mut outcome),
        None => {}
    }
    for clarification in r.clarifications.iter().flatten() {
        outcome.push(clarification.question.text.clone());
        let marks = clarification.question.marks.iter().flatten();
        outcome.extend(marks.map(|mark| mark.note.clone()));
        if let Some(reply) = &clarification.reply {
            outcome.push(reply.text.clone());
            let answers = reply.mark_answers.iter().flatten();
            outcome.extend(answers.map(|answer| answer.text.clone()));
        }
    }
    conn.execute(
        "INSERT INTO requests_fts VALUES (?,?,?,?,?,?,?,?)",
        params![
            rid,
            r.authority.recipient_id.as_str(),
            r.identity.project_id.as_str(),
            r.presentation.title,
            r.presentation.summary,
            r.presentation.question,
            labels,
            outcome.join(" ")
        ],
    )?;
    Ok(())
}

fn notifies(r: &DecisionRequest) -> bool {
    matches!(
        r.revision.state,
        RequestState::Open | RequestState::Reference
    )
}

fn save_publication(conn: &Connection, r: &DecisionRequest) -> Result<()> {
    let seq = save(conn, r)?;
    if notifies(r) {
        let seq = seq.ok_or(INTERNAL)?;
        conn.execute(
            "INSERT OR REPLACE INTO notification_intents(request_id,revision,event_seq)
            VALUES (?1,?2,?3)",
            params![r.identity.request_id.as_str(), r.revision.revision, seq],
        )?;
        push::enqueue(
            conn,
            r.authority.recipient_id.as_str(),
            r.identity.request_id.as_str(),
            seq,
            matches!(r.interaction, InteractionSpec::Artifact(_)),
        )?;
    }
    Ok(())
}

pub(super) fn save_settlement(
    conn: &Connection,
    r: &DecisionRequest,
    exclude_credential: Option<&str>,
) -> Result<()> {
    let rid = r.identity.request_id.as_str();
    let had_intent =
        conn.execute("DELETE FROM notification_intents WHERE request_id=?", [rid])? != 0;
    if let Some(seq) = save(conn, r)? {
        if had_intent {
            push::enqueue_clear(conn, r, seq, exclude_credential)?;
        }
    }
    Ok(())
}

fn store_revision(conn: &Connection, r: &DecisionRequest) -> Result<()> {
    save_publication(conn, r)?;
    blobs::attach(conn, r)
}

pub(super) fn receipt(r: &DecisionRequest) -> Value {
    let (card, open) = core::request_links(&r.authority.recipient_id, &r.identity.request_id);
    json!({"requestId":r.identity.request_id,"projectId":r.identity.project_id,
        "cardUrl":card,"openUrl":open,
        "conversationId":r.identity.conversation_id,"revision":r.revision.revision,
        "contentDigest":r.revision.content_digest,"state":r.revision.state,
        "published":r.revision.state!=RequestState::Staged,"replayed":false,"request":r})
}

fn warnings(request: &DecisionRequest, html_warnings: Vec<core::QualityWarning>) -> Value {
    json!(core::AuthoringDiagnostics::collect(request, html_warnings).warnings)
}

pub(super) fn ensure_links(value: &mut Value, account_id: &str) -> Result<()> {
    if value.get("cardUrl").is_some() && value.get("openUrl").is_some() {
        return Ok(());
    }
    let account = account_id.parse().map_err(|_| INTERNAL)?;
    let id = value["requestId"]
        .as_str()
        .ok_or(INTERNAL)?
        .parse()
        .map_err(|_| INTERNAL)?;
    let (card, open) = core::request_links(&account, &id);
    let fields = value.as_object_mut().ok_or(INTERNAL)?;
    fields.entry("cardUrl").or_insert(json!(card));
    fields.entry("openUrl").or_insert(json!(open));
    Ok(())
}

fn header_key(auth: &Auth) -> Result<Option<String>> {
    auth.headers
        .get("idempotency-key")
        .map(|key| key.to_str().map(str::to_owned).map_err(|_| INVALID))
        .transpose()
}

fn check_key(auth: &Auth, input: &Value) -> Result<()> {
    if let Some(key) = header_key(auth)? {
        if input["idempotencyKey"].as_str() != Some(&key) {
            return Err(INVALID);
        }
    }
    Ok(())
}

#[derive(Clone)]
struct Created(Value);

async fn create(auth: Auth, Json(input): Json<Value>) -> Result<Response> {
    check_key(&auth, &input)?;
    let claimed = input["t3ProjectId"].as_str().map(str::to_owned);
    let t3 = input["returnRoute"]["verifiedConversationLink"]
        .as_str()
        .is_some_and(core::ThreadUrl::is_t3);
    let granted = t3 && claimed.is_none() && auth.has_t3_grant().await?;
    let db = auth.db.clone();
    let create = auth.run(move |conn, account, caller| {
        let mut result = create_request(conn, account, caller, input, None, false)?;
        if result["routeReady"] == false {
            let link = result["request"]["returnRoute"]["verifiedConversationLink"]
                .as_str()
                .ok_or(INTERNAL)?;
            let task = meatbox_harness::webhook_task(&account.account_id, link);
            let issue = t3_binding::route_issue(
                conn,
                account,
                caller,
                link,
                result["projectId"].as_str().ok_or(INTERNAL)?,
                claimed.as_deref(),
                granted,
            )?;
            result["setup"] = json!({"schedule_task":task});
            if let Some(issue) = issue {
                result["routeIssue"] = issue;
            }
        }
        let mut response = Json(&result).into_response();
        response.extensions_mut().insert(Created(result));
        Ok(response)
    });
    let mut response = create.await?;
    if let Some(Created(mut result)) = response.extensions_mut().remove() {
        let body = tokio::task::spawn_blocking(move || {
            t3_binding::offer_wake_change(&db, &mut result);
            Json(result).into_response().into_body()
        });
        *response.body_mut() = body.await.map_err(|_| INTERNAL)?;
    }
    Ok(response)
}

pub(super) fn create_request(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    mut input: Value,
    inline: Option<Vec<blobs::Inline>>,
    check: bool,
) -> Result<Value> {
    let key = input["idempotencyKey"].as_str().ok_or(INVALID)?.to_owned();
    let mut normalized;
    let replay_input = if inline.is_some() {
        normalized = input.clone();
        normalized.as_object_mut().ok_or(INVALID)?.remove("mode");
        &normalized
    } else {
        &input
    };
    let replay = Replay::new(account, caller, "create", &key, replay_input)?;
    if !check {
        if let Some(mut response) = replay.read(conn, "replayed")? {
            if response["published"] == false {
                let rid = response["requestId"].as_str().ok_or(INTERNAL)?;
                let (current, published) = load_with_publication(conn, account, caller, rid)?;
                let origin = t3_origin(conn, account, rid)?;
                response = receipt(&current);
                response["replayed"] = json!(true);
                response["warnings"] = warnings(
                    &current,
                    blobs::html_brief_warnings(conn, account, &current),
                );
                response["published"] = json!(published);
                let staged = current.revision.state == RequestState::Staged
                    && !matches!(current.interaction, InteractionSpec::Artifact(_));
                if let Some(link) = t3_link(&current.return_route).filter(|_| staged) {
                    response["routeReady"] = json!(t3_binding::ready(
                        conn,
                        account,
                        caller,
                        current.identity.conversation_id.as_str(),
                        link,
                        current.identity.project_id.as_str(),
                        origin.as_deref(),
                    )?);
                }
            } else {
                ensure_links(&mut response, &account.account_id)?;
                if let Ok(current) =
                    serde_json::from_value::<DecisionRequest>(response["request"].clone())
                {
                    response["warnings"] = warnings(
                        &current,
                        blobs::html_brief_warnings(conn, account, &current),
                    );
                }
            }
            return Ok(response);
        }
    }
    let kind = input["interaction"]["kind"]
        .as_str()
        .ok_or(INVALID)?
        .to_owned();
    caller.operation(&kind)?;
    let project = resolve(conn, account, caller, &input, &kind)?;
    if input.get("evidence").is_none() {
        input["evidence"] = json!({"attachments":[]});
    }
    blobs::expand_comparisons(conn, account, caller, &project.project_id, &mut input)?;
    let mut state = match input["mode"].as_str() {
        Some("staged") => RequestState::Staged,
        Some("publish") => published_state(&input["interaction"]["kind"]),
        _ => return Err(INVALID),
    };
    let rid = id("req")?;
    let conversation = input["conversationId"]
        .as_str()
        .or(input["standaloneOwnerId"].as_str())
        .unwrap_or(&rid);
    let mut routing = input["returnRoute"].clone();
    if routing.get("t3Workflow").is_some()
        || ["workflow", "runId", "waitName"]
            .iter()
            .any(|key| input.get(key).is_some())
    {
        return Err(FORBIDDEN);
    }
    if let Some(workflow) = input.get("t3Workflow") {
        if !routing.is_object() {
            return Err(INVALID);
        }
        routing["t3Workflow"] = workflow.clone();
        routing["waitSchema"] = input["waitSchema"].clone();
    } else if input.get("waitSchema").is_some() {
        return Err(FORBIDDEN);
    }
    events::workflow_route(conn, caller, conversation, &routing)?;
    let route = if check {
        events::consumer_active(conn, account, conversation, &project.project_id)?;
        serde_json::from_value(input["returnRoute"].clone()).map_err(|_| INVALID)?
    } else {
        events::route(
            conn,
            account,
            caller,
            conversation,
            &routing,
            false,
            Some(&project.project_id),
        )?
    };
    let setup = match t3_link(&route) {
        Some(link) if kind != "artifact" && !check => !t3_binding::ready(
            conn,
            account,
            caller,
            conversation,
            link,
            &project.project_id,
            input["t3ProjectId"].as_str(),
        )?,
        _ => false,
    };
    if setup {
        state = RequestState::Staged;
    }
    let at = clock()?;
    let schema = input
        .get("schemaVersion")
        .cloned()
        .unwrap_or(json!(SCHEMA_VERSION));
    let raw = json!({"schemaVersion":schema,"identity":{"requestId":rid,
            "workspaceId":account.account_id,"projectId":project.project_id,
            "conversationId":conversation},
            "revision":{"revision":1,"receivedAt":at,"state":state},
            "authority":{"recipientId":account.account_id,"publisherId":caller.credential_id},
            "presentation":{"projectDisplay":project.display_name},"returnRoute":route});
    let request = build(raw, &input, at)?;
    let html_warnings =
        blobs::inspect_html_briefs(conn, account, &request, inline.as_deref().unwrap_or(&[]))?;
    if let Some(files) = inline {
        blobs::verify_inline(conn, account, &request, files, check)?;
    }
    if check {
        let mut result = receipt(&request);
        result["warnings"] = warnings(&request, html_warnings);
        return Ok(result);
    }
    conn.execute(
        "INSERT INTO requests(request_id,account_id,project_id,publisher_id,conversation_id,
            current_revision,t3_project_id) VALUES (?,?,?,?,?,1,?)",
        params![
            rid,
            account.account_id,
            project.project_id,
            caller.credential_id,
            conversation,
            input["t3ProjectId"].as_str()
        ],
    )?;
    store_revision(conn, &request)?;
    let mut result = receipt(&request);
    if setup {
        result["routeReady"] = json!(false);
    }
    let mut result = replay.save(conn, &project.project_id, result)?;
    result["warnings"] = warnings(&request, html_warnings);
    Ok(result)
}

fn t3_link(route: &core::ReturnRoute) -> Option<&str> {
    route.verified_conversation_link.as_deref().filter(|link| {
        core::ThreadUrl::is_t3(link)
            && (meatbox_harness::owner_for(link) == route.owner_consumer_id
                || route.owner_consumer_id.as_str().starts_with("t3-mcp-"))
    })
}

async fn publish(
    auth: Auth,
    Path(rid): Path<String>,
    Json(input): Json<Value>,
) -> Result<Response> {
    let key = header_key(&auth)?;
    auth.run(move |conn, account, caller| {
        Ok(Json(publish_request(conn, account, caller, rid, input, key)?).into_response())
    })
    .await
}

pub(super) fn publish_request(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    rid: String,
    input: Value,
    key: Option<String>,
) -> Result<Value> {
    let mut r = load(conn, account, caller, &rid)?;
    caller.publisher(&r)?;
    let scoped = json!({"requestId":rid,"body":input});
    let replay = Replay::new(
        account,
        caller,
        "publish",
        key.as_deref().unwrap_or(&rid),
        &scoped,
    )?;
    if let Some(mut response) = replay.read(conn, "replayed")? {
        ensure_links(&mut response, &account.account_id)?;
        return Ok(response);
    }
    check_staged(&r, revision_number(&input["revision"])?)?;
    let project = r.identity.project_id.as_str().to_owned();
    if input["returnRoute"].is_null() {
        let conversation = r.identity.conversation_id.as_str();
        events::consumer_active(conn, account, conversation, &project)?;
    } else {
        r.return_route = events::route(
            conn,
            account,
            caller,
            r.identity.conversation_id.as_str(),
            &input["returnRoute"],
            false,
            Some(&project),
        )?;
    }
    if let Some(link) = t3_link(&r.return_route) {
        let origin = t3_origin(conn, account, &rid)?;
        if !matches!(r.interaction, InteractionSpec::Artifact(_))
            && !t3_binding::ready(
                conn,
                account,
                caller,
                r.identity.conversation_id.as_str(),
                link,
                &project,
                origin.as_deref(),
            )?
        {
            return Err(conflict("t3_setup_required", &r));
        }
    }
    r.revision.state = published_state(&json!(r.interaction)["kind"]);
    r.revision.updated_at = clock()?;
    let issues = r.validate_for_publish(r.revision.updated_at);
    if !issues.is_empty() {
        return Err(Error::validation(issues));
    }
    save_publication(conn, &r)?;
    replay.save(conn, &project, receipt(&r))
}

async fn detail(auth: Auth, Path(rid): Path<String>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        Ok(Json(request_detail(conn, account, caller, rid)?).into_response())
    })
    .await
}

pub(super) fn request_detail(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    rid: String,
) -> Result<Value> {
    let r = load(conn, account, caller, &rid)?;
    let (delivery, replacement): (Option<String>, Option<String>) = conn.query_row(
        "SELECT delivery_state,replacement_request_id FROM active_requests WHERE request_id=?",
        [&rid],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    let clarifications = r
        .clarifications
        .as_ref()
        .map(|items| -> Result<Vec<Value>> {
            items
                .iter()
                .zip(question_ids(conn, &rid)?)
                .map(|(item, event)| {
                    let mut entry = json!(item);
                    let payload = question_payload(conn, &event)?;
                    for key in ["goBackTo", "afterDigests"] {
                        if let Some(value) = payload.get(key) {
                            entry[key] = value.clone();
                        }
                    }
                    entry["questionEventId"] = json!(event);
                    Ok(entry)
                })
                .collect()
        })
        .transpose()?;
    let mut request = json!(r);
    for item in request
        .get_mut("clarifications")
        .and_then(Value::as_array_mut)
        .into_iter()
        .flatten()
    {
        if let Some(reply) = item.get_mut("reply").and_then(Value::as_object_mut) {
            reply.remove("markAnswers");
        }
    }
    let replacement = replacement.filter(|next| load(conn, account, caller, next).is_ok());
    let (card, open) = core::request_links(&r.authority.recipient_id, &r.identity.request_id);
    Ok(
        json!({"request":request,"outcome":r.outcome,"deliveryState":delivery,
            "cardUrl":card,"openUrl":open,
            "clarifications":clarifications,"replacementRequestId":replacement}),
    )
}

async fn revisions(auth: Auth, Path(rid): Path<String>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        let r = load(conn, account, caller, &rid)?;
        let revisions = sync::values(
            conn,
            "SELECT request_json FROM request_revisions WHERE request_id=?1 AND
            (?2 OR published) ORDER BY revision",
            params![
                rid,
                caller.sees_unpublished(r.authority.publisher_id.as_str())
            ],
        )?;
        Ok(Json(json!({"revisions":revisions})).into_response())
    })
    .await
}

async fn revision(auth: Auth, Path((rid, rev)): Path<(String, u32)>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        let r = load(conn, account, caller, &rid)?;
        let raw: String = conn
            .query_row(
                "SELECT request_json FROM request_revisions WHERE request_id=?1 AND
            (?2 OR published) AND revision=?3",
                params![
                    rid,
                    caller.sees_unpublished(r.authority.publisher_id.as_str()),
                    rev
                ],
                |r| r.get(0),
            )
            .optional()?
            .ok_or(MISSING)?;
        Ok(Json(json!({"request":serde_json::from_str::<Value>(&raw)?})).into_response())
    })
    .await
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Revise {
    request_id: core::RequestId,
    base_revision: u32,
    replacement: DecisionRequest,
    reply_to_event_id: Option<core::EventId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    mark_answers: Option<Vec<core::MarkAnswer>>,
}

async fn revise(auth: Auth, Path(rid): Path<String>, Json(input): Json<Value>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        Ok(Json(revise_request(conn, account, caller, &rid, &input, None)?).into_response())
    })
    .await
}

pub(super) fn revise_request(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    rid: &str,
    input: &Value,
    inline: Option<Vec<blobs::Inline>>,
) -> Result<Value> {
    let mut r = load(conn, account, caller, rid)?;
    caller.publisher(&r)?;
    let (base_revision, submitted, answers) = if inline.is_some() {
        (
            revision_number(&input["baseRevision"])?,
            None,
            mark_answers(&input["manifest"]["markAnswers"])?,
        )
    } else {
        let mut input = input.clone();
        if let Some(presentation) = input.pointer_mut("/replacement/presentation") {
            inherit_thread_url(presentation, &json!(r.presentation.thread_url));
        }
        let issues = core::validate_publish(&input["replacement"], clock()?);
        if !issues.is_empty() {
            return Err(Error::validation(issues));
        }
        let command: Revise = core::decode_write(&input).map_err(Error::validation)?;
        check_request(rid, &command.request_id)?;
        (
            command.base_revision,
            Some(command.replacement),
            command.mark_answers,
        )
    };
    check_revision(&r, base_revision)?;
    let next = r.revision.revision.checked_add(1).ok_or(INVALID)?;
    let mut replacement = if let Some(submitted) = submitted {
        if submitted.revision.revision != next {
            return Err(Error::new(StatusCode::BAD_REQUEST, "invalid_revision"));
        }
        submitted
    } else {
        let mut manifest = input["manifest"].clone();
        let kind = manifest["interaction"]["kind"].as_str().ok_or(INVALID)?;
        if kind == "permission" && manifest["explicitProjectConfirmed"] != true {
            return Err(INVALID);
        }
        if kind == "permission"
            || input.get("project").is_some()
            || manifest.get("project").is_some()
        {
            let target = json!({"explicitProject":input["project"],"project":manifest["project"]});
            if resolve(conn, account, caller, &target, kind)?.project_id
                != r.identity.project_id.as_str()
            {
                return Err(FORBIDDEN);
            }
        }
        let mut raw = json!(r);
        raw["revision"] = json!({"revision":next,"receivedAt":r.revision.received_at,
            "state":revision_state(&r, &manifest["interaction"]["kind"])});
        if let Some(version) = manifest.get("schemaVersion") {
            raw["schemaVersion"] = version.clone();
        }
        if r.authority.explicit_project_confirmed {
            manifest["explicitProjectConfirmed"] = json!(true);
        }
        if manifest.get("evidence").is_none() {
            manifest["evidence"] = json!({"attachments":[]});
        }
        blobs::expand_comparisons(
            conn,
            account,
            caller,
            r.identity.project_id.as_str(),
            &mut manifest,
        )?;
        build(raw, &manifest, clock()?)?
    };
    let kind = &json!(replacement.interaction)["kind"];
    caller.operation(kind.as_str().ok_or(INVALID)?)?;
    let state = revision_state(&r, kind);
    if replacement.identity != r.identity
        || replacement.authority.publisher_id != r.authority.publisher_id
        || replacement.authority.recipient_id != r.authority.recipient_id
        || r.authority.explicit_project_confirmed
            && !replacement.authority.explicit_project_confirmed
        || replacement.return_route != r.return_route
        || replacement.outcome.is_some()
        || replacement.revision.state != state
    {
        return Err(Error::new(
            StatusCode::UNPROCESSABLE_ENTITY,
            "invalid_replacement",
        ));
    }
    if state != RequestState::Staged {
        events::consumer_active(
            conn,
            account,
            r.identity.conversation_id.as_str(),
            r.identity.project_id.as_str(),
        )?;
    }
    if state == RequestState::Open && matches!(r.interaction, InteractionSpec::Artifact(_)) {
        if let Some(link) = t3_link(&r.return_route) {
            let origin = t3_origin(conn, account, rid)?;
            if !t3_binding::ready(
                conn,
                account,
                caller,
                r.identity.conversation_id.as_str(),
                link,
                r.identity.project_id.as_str(),
                origin.as_deref(),
            )? {
                return Err(conflict("t3_setup_required", &r));
            }
        }
    }
    if let Some(event) = input["replyToEventId"].as_str() {
        if !matches!(
            r.revision.state,
            RequestState::WaitingForReply | RequestState::Open
        ) {
            return Err(INVALID);
        }
        let summary = replacement.revision.change_summary.as_deref();
        record_reply(conn, &mut r, event, summary.ok_or(INVALID)?, answers)?;
        check_version(conn, event, &replacement)?;
    } else if answers.is_some() {
        return Err(INVALID);
    } else if r.revision.state == RequestState::WaitingForReply {
        return Err(conflict("reply_required", &r));
    }
    let at = clock()?;
    replacement.revision.received_at = r.revision.received_at;
    replacement.revision.updated_at = at;
    replacement.presentation.project_display = r.presentation.project_display.clone();
    replacement.clarifications = r.clarifications.clone();
    r.revise(
        core::RevisionUpdate {
            request_id: r.identity.request_id.clone(),
            base_revision,
            replacement,
        },
        at,
    )
    .map_err(Error::validation)?;
    let html_warnings =
        blobs::inspect_html_briefs(conn, account, &r, inline.as_deref().unwrap_or(&[]))?;
    if let Some(files) = inline {
        blobs::verify_inline(conn, account, &r, files, false)?;
    }
    conn.execute(
        "UPDATE requests SET current_revision=? WHERE request_id=?",
        params![next, rid],
    )?;
    store_revision(conn, &r)?;
    let mut result = receipt(&r);
    result["warnings"] = warnings(&r, html_warnings);
    Ok(result)
}

fn revision_state(r: &DecisionRequest, kind: &Value) -> RequestState {
    if r.revision.state == RequestState::Staged {
        RequestState::Staged
    } else {
        published_state(kind)
    }
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Cancel {
    #[serde(flatten)]
    request: core::CancellationRequest,
    replacement_request_id: Option<core::RequestId>,
    #[serde(default)]
    handled_elsewhere: bool,
}

async fn cancel(auth: Auth, Path(rid): Path<String>, Json(input): Json<Value>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        Ok(Json(cancel_request(conn, account, caller, &rid, &input)?).into_response())
    })
    .await
}

pub(super) fn cancel_request(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    rid: &str,
    input: &Value,
) -> Result<Value> {
    let command: Cancel = core::decode_write(input).map_err(Error::validation)?;
    check_request(rid, &command.request.request_id)?;
    let mut r = load(conn, account, caller, rid)?;
    if caller.require_owner().is_err() {
        caller.publisher(&r)?
    }
    check_revision(&r, command.request.base_revision)?;
    text(&json!(command.request.reason))?;
    r.cancel(&command.request, clock()?)
        .map_err(Error::validation)?;
    if let Some(replacement) = &command.replacement_request_id {
        let next = load(conn, account, caller, replacement.as_str())?;
        if replacement.as_str() == rid
            || next.identity.project_id != r.identity.project_id
            || next.revision.state == RequestState::Superseded
        {
            return Err(INVALID);
        }
        conn.execute(
            "UPDATE requests SET replacement_request_id=? WHERE request_id=?",
            params![replacement.as_str(), rid],
        )?;
        r.outcome = Some(TerminalOutcome::Superseded);
        r.revision.state = RequestState::Superseded;
    } else if command.handled_elsewhere {
        r.outcome = Some(TerminalOutcome::HandledElsewhere);
        r.revision.state = RequestState::HandledElsewhere;
    }
    events::retire(conn, rid, None)?;
    save_settlement(conn, &r, Some(&caller.credential_id))?;
    Ok(json!({"request":r,"outcome":r.outcome}))
}

async fn answer(auth: Auth, Path(rid): Path<String>, Json(input): Json<Value>) -> Result<Response> {
    commit_answer(auth, rid, input, false).await
}
async fn correct(
    auth: Auth,
    Path(rid): Path<String>,
    Json(input): Json<Value>,
) -> Result<Response> {
    commit_answer(auth, rid, input, true).await
}

async fn commit_answer(
    auth: Auth,
    rid: String,
    input: Value,
    correction: bool,
) -> Result<Response> {
    check_key(
        &auth,
        if correction {
            &input["submission"]
        } else {
            &input
        },
    )?;
    auth.run(move |conn, account, caller| {
        caller.require_owner()?;
        let mut r = load(conn, account, caller, &rid)?;
        if correction && matches!(r.interaction, InteractionSpec::Permission(_)) {
            return Err(Error::new(
                StatusCode::FORBIDDEN,
                "permission_not_correctable",
            ));
        }
        let raw = if correction {
            &input["submission"]
        } else {
            &input
        };
        if raw["requestId"].as_str().is_some_and(|v| v != rid) {
            return Err(Error::new(StatusCode::BAD_REQUEST, "request_mismatch"));
        }
        let submission: AnswerSubmission = core::decode_write(raw).map_err(Error::validation)?;
        let key = submission.idempotency_key.clone();
        let replay = Replay::owner(
            account,
            caller,
            if correction { "correct" } else { "answer" },
            key.as_str(),
            &input,
        )?;
        let replayed = replay.read(conn, "replay");
        if let Ok(Some(response)) = replayed {
            return Ok(Json(response).into_response());
        }
        let rev = r.revision.revision;
        if !correction && r.revision.state == RequestState::Answered {
            return Err(Error(
                StatusCode::CONFLICT,
                "already_answered",
                json!({"winningOutcome":r.outcome,"currentRevision":rev}),
            ));
        }
        replayed?;
        if submission.base_revision != rev {
            return Err(conflict("stale_revision", &r));
        }
        let at = clock()?;
        if r.revision.expires_at.is_some_and(|end| at >= end) {
            return Err(conflict("expired", &r));
        }
        let eid = id("evt")?;
        let event_id = eid.parse().map_err(|_| INTERNAL)?;
        let event = if correction {
            let change: AnswerCorrection = core::decode_write(&input).map_err(Error::validation)?;
            let mut stmt =
                conn.prepare("SELECT event_id FROM delivery_events WHERE request_id=?")?;
            let prior: Vec<core::EventId> = stmt
                .query_map([&rid], |row| row.get::<_, String>(0))?
                .collect::<rusqlite::Result<Vec<_>>>()?
                .into_iter()
                .filter_map(|raw| raw.parse().ok())
                .collect();
            let event = r
                .correct(change, event_id, &prior, at)
                .map_err(Error::validation)?;
            events::retire(conn, &rid, input["supersedesEventId"].as_str())?;
            event
        } else {
            let issues = core::validate_answer(&json!(r), raw, at);
            if !issues.is_empty() {
                return Err(Error::validation(issues));
            }
            let record = Box::new(AnswerRecord {
                event_id: event_id.clone(),
                answered_at: at,
                submission,
            });
            r.revision.state = RequestState::Answered;
            r.revision.updated_at = at;
            r.outcome = Some(TerminalOutcome::Answered(record.clone()));
            core::EventEnvelope {
                event_id,
                owner_consumer_id: r.return_route.owner_consumer_id.clone(),
                conversation_id: r.identity.conversation_id.clone(),
                supersedes_event_id: None,
                delivery: core::DeliveryState::Saved,
                payload: core::EventPayload::Answer(record),
            }
        };
        if conn.execute(
            "UPDATE requests SET outcome_event_id=? WHERE request_id=? AND
             current_revision=? AND outcome_event_id IS ?",
            params![eid, rid, rev, input["supersedesEventId"].as_str()],
        )? != 1
        {
            return Err(conflict("already_answered", &r));
        }
        if correction {
            save(conn, &r)?;
        } else {
            events::retire(conn, &rid, None)?;
            save_settlement(conn, &r, Some(&caller.credential_id))?;
        }
        blobs::promote_answer_blobs(conn, account, caller, &r)?;
        events::insert(
            conn,
            &r,
            &eid,
            &json!(event.payload),
            event.supersedes_event_id.as_ref().map(|v| v.as_str()),
        )?;
        replay
            .save(
                conn,
                r.identity.project_id.as_str(),
                json!({"status":"committed","replay":false,"outcome":r.outcome,
            "event":event,"currentRevision":rev}),
            )
            .map(|v| Json(v).into_response())
    })
    .await
}

fn text(value: &Value) -> Result<&str> {
    value
        .as_str()
        .filter(|s| !s.trim().is_empty())
        .ok_or(INVALID)
}

#[derive(Serialize, Deserialize)]
struct Marks {
    marks: Vec<core::ImageMark>,
}

fn marks(value: &Value) -> Result<Option<Vec<core::ImageMark>>> {
    if value.is_null() || value.as_array().is_some_and(Vec::is_empty) {
        return Ok(None);
    }
    let Marks { marks } = core::decode_write(&json!({"marks":value})).map_err(Error::validation)?;
    Ok(Some(marks))
}

fn mark_answers(value: &Value) -> Result<Option<Vec<core::MarkAnswer>>> {
    if value.is_null() {
        return Ok(None);
    }
    core::decode_write(value)
        .map(Some)
        .map_err(Error::validation)
}

fn question_ids(conn: &Connection, rid: &str) -> Result<Vec<String>> {
    Ok(conn
        .prepare(
            "SELECT c.question_event_id FROM clarifications c
            JOIN delivery_events e ON e.event_id=c.question_event_id
            WHERE c.request_id=? ORDER BY e.rowid",
        )?
        .query_map([rid], |row| row.get(0))?
        .collect::<rusqlite::Result<_>>()?)
}

fn question_payload(conn: &Connection, event: &str) -> Result<Value> {
    let raw: String = conn.query_row(
        "SELECT payload_json FROM delivery_events WHERE event_id=?",
        [event],
        |row| row.get(0),
    )?;
    Ok(serde_json::from_str(&raw)?)
}

fn earlier_version(conn: &Connection, r: &DecisionRequest, target: &Value) -> Result<Value> {
    let issue = |fix: &str| {
        Error(
            StatusCode::UNPROCESSABLE_ENTITY,
            "invalid_version",
            json!({"fix":fix}),
        )
    };
    let number = revision_number(target)?;
    if number == 0 || number >= r.revision.revision {
        return Err(issue("Name an earlier revision of this request."));
    }
    let raw: Option<String> = conn
        .query_row(
            "SELECT request_json FROM request_revisions
            WHERE request_id=? AND revision=? AND published",
            params![r.identity.request_id.as_str(), number],
            |row| row.get(0),
        )
        .optional()?;
    let earlier: Option<DecisionRequest> = raw.map(|raw| serde_json::from_str(&raw)).transpose()?;
    let digests = earlier
        .and_then(|earlier| earlier.after_digests())
        .ok_or_else(|| issue("Name a published revision that has an After image."))?;
    Ok(json!(digests))
}

fn check_version(conn: &Connection, event: &str, replacement: &DecisionRequest) -> Result<()> {
    let expected = &question_payload(conn, event)?["afterDigests"];
    if expected.is_null() || *expected == json!(replacement.after_digests()) {
        return Ok(());
    }
    Err(Error(
        StatusCode::UNPROCESSABLE_ENTITY,
        "wrong_version",
        json!({"afterDigests":expected,
            "fix":"Send the After images whose digests are in afterDigests."}),
    ))
}

fn stop_waiting(conn: &Connection, r: &mut DecisionRequest, input: &Value) -> Result<Value> {
    if ["marks", "goBackTo", "anchors"]
        .iter()
        .any(|key| !input[key].is_null())
        || !(input["text"].is_null() || input["text"] == "")
    {
        return Err(INVALID);
    }
    let rid = r.identity.request_id.as_str().to_owned();
    let event = question_ids(conn, &rid)?
        .pop()
        .ok_or_else(|| conflict("not_waiting", r))?;
    if r.revision.state != RequestState::Open {
        check_revision(r, revision_number(&input["baseRevision"])?)?;
        if r.revision.state != RequestState::WaitingForReply {
            return Err(conflict("not_waiting", r));
        }
        r.revision.state = RequestState::Open;
        r.revision.updated_at = clock()?.max(r.revision.updated_at);
        save(conn, r)?;
    }
    Ok(json!({"status":"committed","replay":false,
        "event":events::get_event(conn,&event)?,"currentRevision":r.revision.revision}))
}

async fn ask(auth: Auth, Path(rid): Path<String>, Json(input): Json<Value>) -> Result<Response> {
    let key = header_key(&auth)?.ok_or(INVALID)?;
    auth.run(move |conn, account, caller| {
        caller.require_owner()?;
        let mut r = load(conn, account, caller, &rid)?;
        let scoped = json!({"requestId":rid,"body":input});
        let replay = Replay::owner(account, caller, "clarify", &key, &scoped)?;
        if let Some(response) = replay.read(conn, "replay")? {
            return Ok(Json(response).into_response());
        }
        if input["requestId"].as_str().is_some_and(|v| v != rid) {
            return Err(Error::new(StatusCode::BAD_REQUEST, "request_mismatch"));
        }
        if input["stopWaiting"] == true {
            let result = stop_waiting(conn, &mut r, &input)?;
            return replay
                .save(conn, r.identity.project_id.as_str(), result)
                .map(|v| Json(v).into_response());
        }
        let rev = revision_number(&input["baseRevision"])?;
        check_revision(&r, rev)?;
        if r.revision.state != RequestState::Open {
            return Err(conflict("not_open", &r));
        }
        let marks = marks(&input["marks"])?;
        let body = match (&input["text"], &marks) {
            (Value::Null, Some(_)) => "",
            (body, Some(_)) => body.as_str().ok_or(INVALID)?,
            (body, None) => text(body)?,
        };
        if let Some(marks) = &marks {
            let issues = r.mark_issues(marks);
            if !issues.is_empty() {
                return Err(Error::validation(issues));
            }
        }
        let question = core::ClarificationQuestion {
            request_id: r.identity.request_id.clone(),
            base_revision: rev,
            text: body.into(),
            marks,
        };
        let anchors: Vec<core::AttachmentId> = input
            .get("anchors")
            .filter(|v| !v.is_null())
            .map(|v| serde_json::from_value(v.clone()))
            .transpose()
            .map_err(|_| INVALID)?
            .unwrap_or_default();
        let attachments = &r.evidence.attachments;
        let known = attachments
            .iter()
            .filter(|a| anchors.contains(&a.id))
            .count();
        if !anchors.is_empty() && (r.blind() || known != anchors.len()) {
            return Err(INVALID);
        }
        let mut payload = json!(core::EventPayload::ClarificationQuestion(question.clone()));
        if let Some(target) = input.get("goBackTo").filter(|v| !v.is_null()) {
            if question.marks.is_some() {
                return Err(INVALID);
            }
            payload["afterDigests"] = earlier_version(conn, &r, target)?;
            payload["goBackTo"] = target.clone();
        }
        let eid = id("evt")?;
        if !anchors.is_empty() {
            payload["anchors"] = json!(anchors);
        }
        events::insert(conn, &r, &eid, &payload, None)?;
        conn.execute(
            "INSERT INTO clarifications(question_event_id,request_id) VALUES (?,?)",
            params![eid, rid],
        )?;
        r.clarifications
            .get_or_insert_with(Vec::new)
            .push(core::Clarification {
                question,
                reply: None,
            });
        r.revision.state = RequestState::WaitingForReply;
        r.revision.updated_at = clock()?;
        save_settlement(conn, &r, Some(&caller.credential_id))?;
        let result = json!({"status":"committed","replay":false,
            "event":events::get_event(conn,&eid)?,"currentRevision":rev});
        replay
            .save(conn, r.identity.project_id.as_str(), result)
            .map(|v| Json(v).into_response())
    })
    .await
}

fn record_reply(
    conn: &Connection,
    r: &mut DecisionRequest,
    event: &str,
    body: &str,
    answers: Option<Vec<core::MarkAnswer>>,
) -> Result<()> {
    let reply = core::ClarificationReply {
        question_event_id: event.parse().map_err(|_| INVALID)?,
        text: body.into(),
        mark_answers: answers.filter(|answers| !answers.is_empty()),
    };
    let index = question_ids(conn, r.identity.request_id.as_str())?
        .iter()
        .position(|id| id == event)
        .ok_or(MISSING)?;
    let item = r
        .clarifications
        .as_mut()
        .and_then(|items| items.get_mut(index))
        .ok_or(INTERNAL)?;
    if item.reply.is_some() {
        return Err(conflict("not_waiting", r));
    }
    let issues = item
        .question
        .answer_issues(reply.mark_answers.as_deref().unwrap_or_default());
    if !issues.is_empty() {
        return Err(Error::validation(issues));
    }
    item.reply = Some(reply.clone());
    if conn.execute(
        "UPDATE clarifications SET reply_json=? WHERE request_id=? AND
            question_event_id=? AND reply_json IS NULL",
        params![
            serde_json::to_string(&reply)?,
            r.identity.request_id.as_str(),
            event
        ],
    )? != 1
    {
        return Err(INTERNAL);
    }
    r.revision.state = RequestState::Open;
    r.revision.updated_at = clock()?.max(r.revision.updated_at);
    Ok(())
}

async fn reply(
    auth: Auth,
    Path((rid, eid)): Path<(String, String)>,
    Json(input): Json<Value>,
) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        Ok(Json(reply_to(conn, account, caller, rid, eid, input)?).into_response())
    })
    .await
}

pub(super) fn reply_to(
    conn: &Connection,
    account: &Account,
    caller: &Credential,
    rid: String,
    eid: String,
    input: Value,
) -> Result<Value> {
    let mut r = load(conn, account, caller, &rid)?;
    caller.publisher(&r)?;
    if r.revision.state == RequestState::Expired {
        return Err(conflict("expired", &r));
    }
    let was_waiting = r.revision.state == RequestState::WaitingForReply;
    if !was_waiting && r.revision.state != RequestState::Open {
        return Err(conflict("not_waiting", &r));
    }
    check_expiry(&r)?;
    let answers = mark_answers(&input["markAnswers"])?;
    record_reply(conn, &mut r, &eid, text(&input["text"])?, answers)?;
    if was_waiting {
        save_publication(conn, &r)?;
    } else {
        save(conn, &r)?;
    }
    Ok(json!({"request":r}))
}

async fn list(auth: Auth) -> Result<Response> {
    summaries(auth, None).await
}

#[derive(Deserialize)]
struct Search {
    q: String,
}
async fn search(
    auth: Auth,
    axum::extract::Query(query): axum::extract::Query<Search>,
) -> Result<Response> {
    let q = query.q.replace('\0', " ");
    let terms = q
        .split_whitespace()
        .map(|s| format!("\"{}\"", s.replace('"', "\"\"")))
        .collect::<Vec<_>>();
    summaries(auth, Some(terms.join(" "))).await
}

async fn summaries(auth: Auth, query: Option<String>) -> Result<Response> {
    auth.run(move |conn, account, caller| {
        let mut data = sync::values(
            conn,
            "SELECT json_patch(json_object(
            'requestId',request_id,'projectId',project_id,
            'conversationId',conversation_id,'revision',current_revision,
            'state',request_json->>'$.revision.state',
            'title',request_json->>'$.presentation.title',
            'summary',request_json->>'$.presentation.summary',
            'question',request_json->>'$.presentation.question',
            'receivedAt',request_json->>'$.revision.receivedAt',
            'updatedAt',request_json->>'$.revision.updatedAt','deliveryState',delivery_state),
            json_object('expiresAt',request_json->>'$.revision.expiresAt',
            'interactionKind',request_json->>'$.interaction.kind',
            'threadUrl',request_json->>'$.presentation.threadUrl',
            'verifiedConversationLink',request_json->>'$.returnRoute.verifiedConversationLink'))
            FROM active_requests WHERE account_id=?1 AND (?2 OR project_id IN
            (SELECT value FROM json_each(?3)))
            AND (?4 IS NULL OR request_id IN (SELECT request_id FROM requests_fts
            WHERE account_id=?1 AND (?2 OR project_id IN (SELECT value FROM
            json_each(?3)))
            AND requests_fts MATCH coalesce(nullif(?4,''),'\"\"')))
            AND ?4 IS NOT '' AND (?5 OR published OR publisher_id=?6)
            ORDER BY updated_at_ns DESC",
            params![
                account.account_id,
                caller.grants.allow_all_projects,
                serde_json::to_string(&caller.grants.allowed_project_ids)?,
                query,
                caller.require_owner().is_ok(),
                caller.credential_id
            ],
        )?;
        let at = clock()?;
        let account_id = account.account_id.parse().map_err(|_| INTERNAL)?;
        for item in &mut data {
            let id = item["requestId"]
                .as_str()
                .ok_or(INTERNAL)?
                .parse()
                .map_err(|_| INTERNAL)?;
            let (card, open) = core::request_links(&account_id, &id);
            item["cardUrl"] = json!(card);
            item["openUrl"] = json!(open);
            let expiry = item["expiresAt"]
                .as_str()
                .and_then(|v| v.parse::<Timestamp>().ok());
            let live = matches!(item["state"].as_str(), Some("open" | "waitingForReply"));
            if live && expiry.is_some_and(|end| at >= end) {
                item["state"] = json!(RequestState::Expired);
            }
        }
        Ok(Json(json!({"requests":data})).into_response())
    })
    .await
}
