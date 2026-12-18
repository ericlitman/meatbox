use super::*;
use axum::{body::Bytes, extract::DefaultBodyLimit, http::header};
use meatbox_harness::{HarnessAdapter, T3HarnessAdapter};

pub(super) fn routes() -> Router<App> {
    Router::new()
        .route("/mcp", post(handle))
        .layer(DefaultBodyLimit::max(8 * 1024 * 1024))
}

fn tools() -> Vec<Value> {
    let context = json!({"type":"object","additionalProperties":false,
        "properties":{"environmentId":{"type":"string"},"threadId":{"type":"string"},
            "projectId":{"type":"string"}},"required":["environmentId","threadId"]});
    let definitions = [
        (
            "context",
            "Resolve the T3 thread, project and delivery route.",
            "",
            "project",
        ),
        (
            "check",
            "Validate a creation manifest and inline attachments without writing.",
            "manifest",
            "project",
        ),
        (
            "ask",
            "Submit a decision, staging it privately until delivery is ready.",
            "manifest idempotencyKey",
            "project",
        ),
        (
            "get",
            "Read the current request, outcome and delivery status.",
            "requestId",
            "",
        ),
        (
            "ack",
            "Acknowledge a delivery to this thread.",
            "eventId",
            "",
        ),
        (
            "reply",
            "Reply to a clarification question.",
            "requestId eventId text",
            "",
        ),
        (
            "connect_return_route",
            "Connect this thread's scheduled webhook and publish.",
            "requestId revision webhookUrl",
            "scheduledTaskId",
        ),
    ];
    definitions
        .into_iter()
        .map(|(name, description, required, optional)| {
            let mut properties = json!({"context":context});
            for key in required
                .split_whitespace()
                .chain(optional.split_whitespace())
            {
                properties[key] = match key {
                    "manifest" => json!({"type":"object","additionalProperties":false,
                    "properties":{"schemaVersion":{"type":"integer"},"project":{"type":"string"},
                    "presentation":{"type":"object"},"evidence":{"type":"object"},
                    "interaction":{"type":"object"},"requiredFeatures":{"type":"array"},
                    "explicitProjectConfirmed":{"type":"boolean"},"expiresAt":{"type":"string"},
                    "contentDigest":{"type":"string"}},
                    "required":["presentation","evidence","interaction"]}),
                    "revision" => json!({"type":"integer","minimum":1}),
                    _ => json!({"type":"string","minLength":1}),
                };
            }
            let keys: Vec<_> = std::iter::once("context")
                .chain(required.split_whitespace())
                .collect();
            json!({"name":name,"description":description,"inputSchema":{"type":"object",
            "properties":properties,"required":keys,"additionalProperties":false}})
        })
        .collect()
}

fn valid(value: &Value, schema: &Value) -> bool {
    match schema["type"].as_str() {
        Some("string") => value.as_str().is_some_and(|s| !s.trim().is_empty()),
        Some("integer") => value.as_u64().is_some_and(|n| n > 0),
        Some("boolean") => value.is_boolean(),
        Some("array") => value.is_array(),
        Some("object") => value.as_object().is_some_and(|obj| {
            schema["additionalProperties"] != false
                || schema["required"].as_array().is_some_and(|keys| {
                    keys.iter()
                        .all(|k| value.get(k.as_str().unwrap()).is_some())
                }) && obj.iter().all(|(k, v)| valid(v, &schema["properties"][k]))
        }),
        _ => false,
    }
}

fn rpc_error(id: &Value, code: i32, message: &str) -> Response {
    Json(json!({"jsonrpc":"2.0","id":id,"error":{"code":code,"message":message}})).into_response()
}

fn agent(
    conn: &Connection,
    account: &Account,
    headers: &HeaderMap,
) -> Result<(Credential, String, String)> {
    let caller = credentials::verify(conn, account, headers)?;
    let (installation, environment) =
        t3_installations::identity(conn, &caller)?.ok_or(FORBIDDEN)?;
    Ok((caller, installation, environment))
}

async fn handle(State(db): State<App>, headers: HeaderMap, body: Bytes) -> Result<Response> {
    if headers.contains_key(header::ORIGIN) {
        return Err(FORBIDDEN);
    }
    let result = tokio::task::spawn_blocking(move || dispatch(db, headers, body))
        .await
        .map_err(|_| INTERNAL)?;
    match result {
        Err(e) if e.0 == StatusCode::UNAUTHORIZED => {
            Ok(([(header::WWW_AUTHENTICATE, "Bearer")], e).into_response())
        }
        other => other,
    }
}

fn dispatch(db: App, headers: HeaderMap, body: Bytes) -> Result<Response> {
    db.run(Access::Read, |conn, account| {
        agent(conn, account, &headers)?;
        Ok(((), false))
    })?;
    let versions: Vec<_> = headers.get_all("mcp-protocol-version").iter().collect();
    if versions
        .iter()
        .any(|v| !matches!(v.to_str(), Ok("2025-06-18" | "2025-11-25")) || *v != versions[0])
    {
        return Ok(StatusCode::BAD_REQUEST.into_response());
    }
    if !headers
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|s| {
            s.split(';')
                .next()
                .unwrap()
                .trim()
                .eq_ignore_ascii_case("application/json")
        })
    {
        return Ok(StatusCode::UNSUPPORTED_MEDIA_TYPE.into_response());
    }
    let Ok(message) = serde_json::from_slice::<Value>(&body) else {
        return Ok(rpc_error(&Value::Null, -32700, "Parse error"));
    };
    let id = &message["id"];
    if message["jsonrpc"] != "2.0"
        || !message["method"].is_string()
        || message
            .get("id")
            .is_some_and(|v| !v.is_string() && !v.is_number())
    {
        return Ok(rpc_error(&Value::Null, -32600, "Invalid request"));
    }
    if id.is_null() {
        return Ok(StatusCode::ACCEPTED.into_response());
    }
    let params = &message["params"];
    let invalid = || rpc_error(id, -32602, "Invalid params");
    if !params.is_null() && !params.is_object() {
        return Ok(invalid());
    }
    let result = match message["method"].as_str().unwrap() {
        "initialize" => {
            let Some(version) = params["protocolVersion"].as_str() else {
                return Ok(invalid());
            };
            json!({"protocolVersion":if version=="2025-06-18"{version}else{"2025-11-25"},
                "capabilities":{"tools":{}},
                "serverInfo":{"name":"meatbox","version":env!("CARGO_PKG_VERSION")}})
        }
        "ping" => json!({}),
        "tools/list" => json!({"tools":tools()}),
        "tools/call" => {
            let Some(tool) = tools().into_iter().find(|t| t["name"] == params["name"]) else {
                return Ok(invalid());
            };
            let name = tool["name"].as_str().unwrap();
            let mut args = params["arguments"].clone();
            if !valid(&args, &tool["inputSchema"]) {
                return Ok(invalid());
            }
            let write = !matches!(name, "context" | "check" | "get");
            let files = if matches!(name, "ask" | "check") {
                blobs::normalize(&db.account, &mut args["manifest"], write)
            } else {
                Ok(vec![])
            };
            let outcome = files.and_then(|files| {
                db.run(
                    if write { Access::Write } else { Access::Read },
                    |conn, account| {
                        let (caller, installation, environment) = agent(conn, account, &headers)?;
                        let session = Session {
                            conn,
                            account,
                            caller,
                            installation,
                            environment,
                        };
                        Ok((session.call(name, &args, files)?, write))
                    },
                )
            });
            let (data, failed) = match outcome {
                Ok(v) => (v, false),
                Err(e) if e.0 == StatusCode::UNAUTHORIZED => return Err(e),
                Err(Error(_, code, mut details)) => {
                    details["code"] = json!(code);
                    if name == "check" {
                        details["pass"] = json!(false);
                    }
                    (details, true)
                }
            };
            json!({"isError":failed,"structuredContent":data,
                "content":[{"type":"text","text":data.to_string()}]})
        }
        _ => return Ok(rpc_error(id, -32601, "Method not found")),
    };
    Ok(Json(json!({"jsonrpc":"2.0","id":id,"result":result})).into_response())
}

struct Session<'a> {
    conn: &'a Connection,
    account: &'a Account,
    caller: Credential,
    installation: String,
    environment: String,
}

impl Session<'_> {
    fn t3_projects(&self, project: &str) -> Result<Vec<String>> {
        Ok(self
            .conn
            .prepare(
                "SELECT t3_project_id FROM t3_installation_projects
                 WHERE installation_id=? AND project_id=?",
            )?
            .query_map(params![self.installation, project], |r| r.get(0))?
            .collect::<rusqlite::Result<Vec<String>>>()?)
    }

    fn task(&self, adapter: &T3HarnessAdapter, request: &str) -> Result<Value> {
        let rid = request.parse().map_err(|_| INTERNAL)?;
        let mut task = adapter.setup(&rid, 1).ok_or(INTERNAL)?["schedule_task"].take();
        let prompt = task["prompt"].as_str().ok_or(INTERNAL)?;
        task["prompt"] = json!(format!(
            "{prompt} Meatbox installation: {}.",
            self.installation
        ));
        Ok(task)
    }

    fn call(&self, name: &str, args: &Value, files: Vec<blobs::Inline>) -> Result<Value> {
        let (conn, account, caller) = (self.conn, self.account, &self.caller);
        let ctx = &args["context"];
        if ctx["environmentId"] != self.environment {
            return Err(FORBIDDEN);
        }
        let mapped = ctx["projectId"]
            .as_str()
            .map(|project| -> Result<String> {
                conn.query_row(
                    "SELECT project_id FROM t3_installation_projects
                WHERE installation_id=? AND t3_project_id=?",
                    params![self.installation, project],
                    |r| r.get(0),
                )
                .optional()?
                .ok_or(FORBIDDEN)
            })
            .transpose()?;
        let adapter = T3HarnessAdapter::new(
            ctx["threadId"].as_str().ok_or(INVALID)?.into(),
            None,
            Some(self.environment.clone()),
            None,
        );
        let link = adapter.verify_deep_link().ok_or(INVALID)?;
        let scoped = format!("{}:{link}", self.installation);
        let owner: meatbox_core::ConsumerId =
            format!("t3-mcp-{}", hex::encode(Sha256::digest(scoped)))
                .parse()
                .map_err(|_| INTERNAL)?;
        let cid = owner.as_str();
        let ready = conn
            .query_row(
                "SELECT credential_id,owner_consumer_id,transport='webhook'
            AND webhook_url IS NOT NULL AND verified_conversation_link=? FROM conversation_routes
            WHERE account_id=? AND conversation_id=?",
                params![link, account.account_id, cid],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, Option<bool>>(2)?,
                    ))
                },
            )
            .optional()?;
        if ready
            .as_ref()
            .is_some_and(|(cred, consumer, _)| cred != &caller.credential_id || consumer != cid)
        {
            return Err(FORBIDDEN);
        }
        let ready = ready.and_then(|r| r.2).unwrap_or(false);
        let route = json!({"ownerConsumerId":cid,"verifiedConversationLink":link});
        let owns = |id: &str| -> Result<bool> {
            let r = inbox::load(conn, account, caller, id)?;
            let still_mapped: bool = conn.query_row(
                "SELECT NOT EXISTS(SELECT 1 FROM t3_installation_requests q
                WHERE q.installation_id=?1 AND q.request_id=?2 AND q.t3_project_id IS NOT NULL
                AND (q.t3_project_id IS NOT coalesce(?3,q.t3_project_id) OR NOT EXISTS(
                    SELECT 1 FROM t3_installation_projects p WHERE p.installation_id=?1
                    AND p.t3_project_id=q.t3_project_id AND p.project_id=?4)))",
                params![
                    self.installation,
                    id,
                    ctx["projectId"].as_str(),
                    r.identity.project_id.as_str()
                ],
                |row| row.get(0),
            )?;
            Ok(still_mapped
                && r.authority.publisher_id.as_str() == caller.credential_id
                && r.identity.conversation_id.as_str() == cid
                && r.return_route.owner_consumer_id == owner
                && mapped
                    .as_ref()
                    .is_none_or(|p| p == r.identity.project_id.as_str()))
        };
        if matches!(name, "context" | "ask" | "check") {
            let mut input = args.get("manifest").cloned().unwrap_or(json!({}));
            let permission = input["interaction"]["kind"] == "permission";
            if permission
                && (input["explicitProjectConfirmed"] != true
                    || args.get("project").or(input.get("project")).is_none())
            {
                return Err(INVALID);
            }
            input["explicitProject"] = args.get("project").cloned().unwrap_or(Value::Null);
            if input.get("project").is_none() {
                input["project"] = json!(mapped);
            }
            let project = match inbox::resolve(conn, account, caller, &input, "publish") {
                Ok(p) => Some(p),
                Err(e) if name == "context" && e.1 == "project_ambiguous" => None,
                Err(e) => return Err(e),
            };
            if mapped
                .as_ref()
                .is_some_and(|id| project.as_ref().is_none_or(|p| &p.project_id != id))
            {
                return Err(FORBIDDEN);
            }
            if name == "context" {
                return Ok(
                    json!({"projects":projects::visible(conn,account,&caller.grants)?,
                    "resolvedProject":project,"ambiguous":project.is_none(),"threadLink":link,
                    "conversationId":cid,"consumerId":cid,"routeReady":ready}),
                );
            }
            let origin = match ctx["projectId"].as_str() {
                Some(id) => Some(id.to_owned()),
                None => {
                    let resolved = project.as_ref().ok_or(INTERNAL)?;
                    let mut ids = self.t3_projects(&resolved.project_id)?;
                    if ids.len() > 1 {
                        return Err(FORBIDDEN);
                    }
                    ids.pop()
                }
            };
            let check = name == "check";
            if !input["presentation"].is_object() {
                return Err(INVALID);
            }
            if link.parse::<meatbox_core::ThreadUrl>().is_ok() {
                input["presentation"]["threadUrl"] = json!(link);
            }
            input["returnRoute"] = route;
            if check {
                input["returnRoute"]["routeRevision"] = json!(1);
                input["returnRoute"]["transport"] = json!("pollOnly");
            }
            let artifact = input["interaction"]["kind"] == "artifact";
            input["mode"] = json!(if ready || artifact {
                "publish"
            } else {
                "staged"
            });
            input["conversationId"] = json!(cid);
            input["idempotencyKey"] = args
                .get("idempotencyKey")
                .cloned()
                .unwrap_or(json!("check"));
            let mut result =
                inbox::create_request(conn, account, caller, input, Some(files), check)?;
            if check {
                return Ok(json!({"pass":true,"issues":[],"resolvedProject":project,
                "attachments":result["request"]["evidence"]["attachments"],"routeReady":ready}));
            }
            let rid = result["requestId"].as_str().ok_or(INTERNAL)?.to_owned();
            if result["replayed"] == true && !owns(&rid)? {
                return Err(FORBIDDEN);
            }
            conn.execute(
                "INSERT OR IGNORE INTO t3_installation_requests VALUES (?,?,?)",
                params![self.installation, rid, origin],
            )?;
            if result["published"] == false {
                use meatbox_core::RequestState::{Cancelled, Staged};
                let state = inbox::load(conn, account, caller, &rid)?.revision.state;
                result["state"] = json!(state);
                result["published"] = json!(!matches!(state, Staged | Cancelled));
                if state == Staged {
                    result["setup"] = json!({"schedule_task":self.task(&adapter, &rid)?,
                        "next":"connect_return_route"});
                }
            }
            return Ok(result);
        }
        let eid = args["eventId"].as_str().unwrap_or_default();
        let rid: String = if matches!(name, "ack" | "reply") {
            let request: String = conn
                .query_row(
                    "SELECT request_id FROM envelopes WHERE account_id=?
                AND event_id=? AND credential_id=? AND conversation_id=? AND owner_consumer_id=?",
                    params![account.account_id, eid, caller.credential_id, cid, cid],
                    |r| r.get(0),
                )
                .optional()?
                .ok_or(FORBIDDEN)?;
            if name == "reply" && args["requestId"] != request {
                return Err(FORBIDDEN);
            }
            request
        } else {
            args["requestId"].as_str().ok_or(INVALID)?.into()
        };
        if !owns(&rid)? {
            return Err(FORBIDDEN);
        }
        match name {
            "get" => {
                let mut detail = inbox::request_detail(conn, account, caller, rid)?;
                detail["revision"] = detail["request"]["revision"]["revision"].clone();
                if let Some(next) = detail["replacementRequestId"].as_str() {
                    if !owns(next)? {
                        detail["replacementRequestId"] = Value::Null;
                    }
                }
                Ok(detail)
            }
            "ack" => events::acknowledge(
                conn,
                account,
                caller,
                eid,
                json!({"eventId":eid,
                "conversationId":cid,"ownerConsumerId":cid}),
            ),
            "reply" => inbox::reply_to(conn, account, caller, rid, eid.into(), args.clone()),
            "connect_return_route" => {
                caller.operation("route")?;
                let mut route = route;
                route["webhookUrl"] = args["webhookUrl"].clone();
                route["transport"] = json!("webhook");
                let mut result = inbox::publish_request(
                    conn,
                    account,
                    caller,
                    rid,
                    json!({"revision":args["revision"],"returnRoute":route}),
                    None,
                    true,
                )?;
                if let Some(task) = args["scheduledTaskId"].as_str() {
                    let request = result["requestId"].as_str().ok_or(INTERNAL)?;
                    let setup = self.task(&adapter, request)?;
                    let mut expected = json!({"prompt":setup["prompt"],
                        "schedule":setup["schedule"],"enabled":true,
                        "boundThreadId":ctx["threadId"],"sendMode":"queue"});
                    if let Some(project) = ctx.get("projectId") {
                        expected["projectId"] = project.clone();
                    } else {
                        let project = result["projectId"].as_str().ok_or(INTERNAL)?;
                        let projects = self.t3_projects(project)?;
                        if let [only] = projects.as_slice() {
                            expected["projectId"] = json!(only);
                        } else {
                            expected["projectIds"] = json!(projects);
                        }
                    }
                    conn.execute(
                        "INSERT OR IGNORE INTO t3_scheduled_tasks VALUES (?,?,?)",
                        params![self.installation, task, expected.to_string()],
                    )?;
                }
                result["routeRevision"] = result["request"]["returnRoute"]["routeRevision"].clone();
                Ok(result)
            }
            _ => Err(INVALID),
        }
    }
}
