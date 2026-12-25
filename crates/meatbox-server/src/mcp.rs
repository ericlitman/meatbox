use super::*;
use axum::{body::Bytes, extract::DefaultBodyLimit, http::header};

pub(super) fn routes() -> Router<App> {
    Router::new()
        .route("/mcp", post(handle))
        .layer(DefaultBodyLimit::max(8 * 1024 * 1024))
}

fn mark_answers_schema() -> Value {
    json!({"type":"array",
        "description":"One short answer per mark, by the mark's number. Name any shortcut you took in that mark's text. A number the person did not send is refused.",
        "items":{"type":"object","additionalProperties":false,"required":["number","text"],
            "properties":{"number":{"type":"integer","minimum":1},"text":{"type":"string"}}}})
}

fn manifest_schema(revision: bool) -> Value {
    let text = json!({"type":"string"});
    let integer = json!({"type":"integer"});
    let boolean = json!({"type":"boolean"});
    let strings = json!({"type":"array","items":text});
    let source = json!({"type":"object","properties":{
        "kind":{"type":"string","enum":["issue","pullRequest"]},"label":text,
        "title":text,"url":text}});
    let presentation = json!({"type":"object","properties":{
        "question":{"type":"string","description":"Name the action or outcome to decide."},
        "title":text,"summary":{"type":"string","description":
            "Keep it short or structured. Prefer lead and context for blocks over 240 characters."},
        "lead":{"type":"string","description":"State the observation that drives the decision."},
        "context":{"type":"string","description":"Give supporting facts, their source and date."},
        "whatWaits":text,
        "ifWrong":{"type":"string","description":
            "Name the concrete risk of a consequential action."},
        "toUndo":{"type":"string","description":
            "Give the recovery step or say what cannot be undone."},
        "projectDisplay":text,"provenance":text,"threadUrl":text,
        "sources":{"type":"array","items":source}}});
    let brief = json!({"type":"object",
        "description":"Use HTML when layout or tables convey more than text or images. Image addresses using http, file, or relative paths fail validation. HTTPS image links pass with an advisory warning because they can change or disappear. Attach evidence images as files and use comparisons for before/after pairs. Do not embed large images. iPhone briefs are limited to 8 MiB.",
        "properties":{
            "desktopPreferred":{"type":"boolean","description":
                "Prefer desktop review. iOS renders HTML briefs directly."},
            "minimumWidthPt":{"type":"integer","description":
                "Set the minimum width in points for Mac cards and inspector sheets."},
            "mobileSummary":{"type":"string","description":
                "Summarize the brief if the attachment exceeds the 8 MiB mobile limit."},
            "allowedFocusIds":{"type":"array","items":text,"description":
                "List exact IDs for focus proposals. Use [] for none."}}});
    let attachment = json!({"type":"object",
        "description":"Supply exactly one of contentText (UTF-8), contentBase64 (standard base64) or availability from prepare_upload (or already attached). Digest and byteSize must match.",
        "properties":{"id":text,"mediaType":text,
        "label":{"type":"string","description":
            "Use a human-readable name, never a generated filename."},
        "accessibleDescription":{"type":"string","description":
            "Explain what the evidence shows and why it matters."},
        "asOf":text,"widthPx":integer,"heightPx":integer,"durationMs":integer,"blindSafe":boolean,
        "webBrief":brief,"peaks":{"type":"array","items":integer},"transcriptAttachmentId":text,
        "contentText":text,"contentBase64":text,"digest":text,"byteSize":integer,
        "availability":{"type":"object","properties":{"kind":text,"reason":text,
            "digest":text,"byteSize":integer}}}});
    let choice = json!({"type":"object","properties":{
        "id":text,"label":text,"effect":{"type":"string","description":"What changes if selected."},
        "attachmentIds":{"type":"array","items":text,"description":
            "Optional. For visual alternatives, list the candidate image IDs for this choice. Omit it for before/after pairs."},
        "requiresFullCoverage":{"type":"boolean","description":
            "Require both images for every expected pair in comparisonManifest."},
        "nonBindingEstimate":{"type":"object","properties":{
            "priceRange":text,"timeEstimate":text,"tradeoff":text}}}});
    let pair = json!({"type":"object","properties":{"id":text,"name":text,
        "beforeAttachmentId":text,"afterAttachmentId":text,"isException":boolean,
        "exceptionSummary":text}});
    let money = json!({"type":"object","properties":{"currency":text,"amount":text}});
    let mut interaction = json!({"type":"object","properties":{
        "kind":{"type":"string","enum":["choice","response","artifact","permission",
            "subset","rank","rate","buildCheck"]},
        "choices":{"type":"array","items":choice},"allowCustomResponse":boolean,
        "optionalScopes":strings,"recommendedChoiceId":text,"wrapUpChoiceId":text,
        "noteRequired":boolean,"comparisonManifest":{"type":"object",
            "description":"Prefer concise comparisons with name, before, after, and changes. Meatbox derives attachment IDs, labels, descriptions, dimensions, counts, and layout. Use the full comparisonManifest for exceptions or missing sides. There is no layout option.",
            "properties":{"pairs":{"type":"array","items":pair}}},
        "promptHint":text,"suggestedNextSteps":strings,"allowWrapUp":boolean,
        "whatChanged":text,"sourceSummary":text,"action":text,"executorId":text,
        "batchId":text,"batchRevision":integer,"batchDigest":text,"payer":text,"vendor":text,
        "unit":text,"quantity":integer,"immutableInputs":strings,"perItemCap":money,
        "totalCap":money,"feesIncluded":boolean,"maxRetries":integer,"refusalOutcome":text}});
    let quantity = json!({"type":"object","properties":{"value":text,"unit":text}});
    let study = json!({"type":"object","properties":{"id":text,"displayLabel":text,
        "attachmentId":text,"attachmentDigest":text}});
    let specialized = json!({"measurementTime":text,"baseline":quantity,"target":quantity,
        "maximumGain":quantity,"maximumIsUpperBound":boolean,"sharedBlocksNote":text,
        "exclusions":strings,"permittedAction":text,"sourceRevision":integer,"blind":boolean,
        "completion":text,"allowNoPreference":boolean,"permittedExceptions":strings,
        "sets":{"type":"array","items":{"type":"object","properties":{
            "id":text,"variants":{"type":"array","items":study}}}},
        "allowNegativeSkip":boolean,"items":{"type":"array","items":{"anyOf":[study,
            {"type":"object","properties":{"id":text,"paths":strings,"estimatedGain":quantity,
                "survives":text,"recovery":text}}]}},
        "scale":{"type":"array","items":{"type":"object","properties":{
            "id":text,"label":text,"meaning":text}}},
        "requiredBuild":text,"previousLaterFromBuild":text,"appLinkUrl":text,
        "checks":{"type":"array","items":{"type":"object","properties":{"id":text,"label":text}}}});
    interaction["properties"]
        .as_object_mut()
        .unwrap()
        .extend(specialized.as_object().unwrap().clone());
    let comparisons = json!({"type":"array",
        "description":"Before/after images, one entry per pair. Meatbox attaches both images and shows them as one pair. Do not repeat them in evidence.attachments or a choice's attachmentIds.",
        "items":{"type":"object","required":["name","before","after","changes"],"properties":{
            "name":{"type":"string","description":"Name what the pair shows, such as Phone."},
            "before":{"type":"string","description":
                "The sha256: digest from prepare_upload of the image before the change."},
            "after":{"type":"string","description":
                "The sha256: digest from prepare_upload of the image after the change."},
            "changes":{"type":"string","description":
                "Say in one sentence what differs between the two images."}}}});
    let mut properties = json!({"schemaVersion":integer,"project":text,"comparisons":comparisons,
        "presentation":presentation,"interaction":interaction,"requiredFeatures":strings,
        "explicitProjectConfirmed":boolean,"expiresAt":text,"contentDigest":text,
        "evidence":{"type":"object","properties":{"declaredItemCount":integer,
            "attachments":{"type":"array","items":attachment}}}});
    let mut required = vec!["presentation", "interaction"];
    if revision {
        properties["changeSummary"] = text;
        properties["invalidatedIds"] = strings;
        properties["markAnswers"] = mark_answers_schema();
        required.push("changeSummary");
    }
    json!({"type":"object","additionalProperties":false,
        "properties":properties,"required":required})
}

fn warnings(receipt: &Value) -> Value {
    use serde::Deserialize;
    let request = meatbox_core::DecisionRequest::deserialize(&receipt["request"]);
    json!(request.map(|r| r.quality_warnings()).unwrap_or_default())
}

fn tools() -> Vec<Value> {
    let context = json!({"type":"object","additionalProperties":false,
        "properties":{"environmentId":{"type":"string"},"threadId":{"type":"string"},
            "projectId":{"type":"string"}},"required":["environmentId","threadId"]});
    let definitions = [
        (
            "context",
            "Resolve the T3 thread, project and delivery route. Returns the account setting showRealAfterPreviews.",
            "",
            "project",
        ),
        (
            "check",
            "Validate a creation manifest and attachments without writing. Run before ask. Returns advisory presentation warnings.",
            "manifest",
            "project",
        ),
        (
            "ask",
            "Submit the checked decision, staging it privately until delivery is ready. Do not submit a request whose question depends on missing evidence. Returns advisory warnings without blocking valid requests.",
            "manifest idempotencyKey",
            "project",
        ),
        (
            "revise",
            "Replace the current revision at baseRevision, including attachments staged with prepare_upload. Requires manifest.changeSummary and, when answering a clarification, replyToEventId. Answer marks by number in manifest.markAnswers. A redraw stays welcome after the person stops waiting. Returns advisory warnings.",
            "requestId baseRevision manifest",
            "replyToEventId project",
        ),
        (
            "prepare_upload",
            "Stage local files for check, ask or revise and return short-lived, single-use upload URLs plus availability objects. Upload each uploadRequired file with curl -fsS -T before calling check, ask or revise.",
            "files",
            "project",
        ),
        (
            "cancel",
            concat!(
                "Close a request at its current revision. Supply a replacement request ID to ",
                "supersede it, or set handledElsewhere to true when the decision was made ",
                "outside Meatbox."
            ),
            "requestId baseRevision reason",
            "replacementRequestId handledElsewhere",
        ),
        (
            "get",
            "Read the current request, outcome and delivery status.",
            "requestId",
            "eventId",
        ),
        (
            "ack",
            "Acknowledge a delivery to this thread.",
            "eventId",
            "",
        ),
        (
            "reply",
            "Reply to a clarification question. Answer marks by number in markAnswers.",
            "requestId eventId text",
            "markAnswers",
        ),
        (
            "connect_return_route",
            "Verify this thread's scheduled task and publish.",
            "requestId revision scheduledTaskId",
            "webhookUrl nonce transport",
        ),
        (
            "challenge_return_route",
            "Issue a single-use T3 outbound verification task for a staged request.",
            "requestId revision",
            "",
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
                    "manifest" => manifest_schema(name == "revise"),
                    "files" => json!({"type":"array","minItems":1,"items":{"type":"object",
                        "additionalProperties":false,"required":["digest","byteSize","mediaType"],
                        "properties":{"digest":{"type":"string","minLength":1,
                        "description":"SHA-256 digest as sha256:<64 lowercase hex>."},
                        "byteSize":{"type":"integer","minimum":0,
                        "description":"Exact byte length of the file."},
                        "mediaType":{"type":"string","minLength":1,
                        "description":"MIME type such as image/png or text/html."}}}}),
                    "revision" | "baseRevision" => json!({"type":"integer","minimum":1}),
                    "handledElsewhere" => json!({"type":"boolean"}),
                    "markAnswers" => mark_answers_schema(),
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
    if let Some(variants) = schema["anyOf"].as_array() {
        return variants.iter().any(|variant| valid(value, variant));
    }
    match schema["type"].as_str() {
        Some("string") => value.as_str().is_some_and(|s| {
            !s.trim().is_empty()
                && schema["minLength"]
                    .as_u64()
                    .is_none_or(|min| s.chars().count() as u64 >= min)
        }),
        Some("integer") => value
            .as_i64()
            .is_some_and(|n| schema["minimum"].as_i64().is_none_or(|min| n >= min)),
        Some("boolean") => value.is_boolean(),
        Some("array") => value.as_array().is_some_and(|items| {
            schema["minItems"]
                .as_u64()
                .is_none_or(|min| items.len() as u64 >= min)
                && (schema["items"].is_null()
                    || items.iter().all(|item| valid(item, &schema["items"])))
        }),
        Some("object") => value.as_object().is_some_and(|obj| {
            schema["additionalProperties"] != false
                || (schema["required"].as_array().is_none_or(|keys| {
                    keys.iter()
                        .all(|k| value.get(k.as_str().unwrap()).is_some())
                }) && obj.iter().all(|(k, v)| {
                    schema["properties"]
                        .get(k)
                        .is_some_and(|property| valid(v, property))
                }))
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
            let manifest = &args["manifest"];
            if ["t3Workflow", "workflow", "waitSchema", "runId", "waitName"]
                .iter()
                .any(|k| manifest.get(k).is_some() || args.get(k).is_some())
                || [
                    manifest["conversationId"].as_str(),
                    manifest["returnRoute"]["ownerConsumerId"].as_str(),
                ]
                .into_iter()
                .flatten()
                .any(|s| s.starts_with("t3-workflow-"))
                || !valid(&args, &tool["inputSchema"])
            {
                return Ok(invalid());
            }
            let write = !matches!(name, "context" | "check" | "get");
            let files = if matches!(name, "ask" | "check" | "revise") {
                blobs::normalize(&db.account, &mut args["manifest"], write)
            } else {
                Ok(vec![])
            };
            let outcome = files.and_then(|files| {
                if matches!(name, "connect_return_route" | "challenge_return_route") {
                    return t3_binding::execute(
                        &db,
                        &headers,
                        &args,
                        true,
                        name == "challenge_return_route",
                    );
                }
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
        let link = meatbox_core::ThreadUrl::t3_route(
            &self.environment,
            ctx["threadId"].as_str().ok_or(INVALID)?,
        )
        .ok_or(INVALID)?;
        let owner: meatbox_core::ConsumerId = t3_binding::mcp_owner(&self.installation, &link)
            .parse()
            .map_err(|_| INTERNAL)?;
        let cid = owner.as_str();
        let ready = conn
            .query_row(
                "SELECT credential_id,owner_consumer_id,CASE WHEN verified_conversation_link=?1
            THEN (SELECT p.project_id FROM t3_return_bindings b JOIN t3_installation_projects p
                USING(account_id,installation_id,t3_project_id)
                WHERE b.account_id=c.account_id AND b.conversation_id=c.conversation_id
                AND b.route_version=c.route_version AND b.installation_id=?4
                AND (?5 IS NULL OR b.t3_project_id=?5)) END
            FROM conversation_routes c WHERE account_id=?2 AND conversation_id=?3",
                params![
                    link,
                    account.account_id,
                    cid,
                    self.installation,
                    ctx["projectId"].as_str()
                ],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, Option<String>>(2)?,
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
        let bound_project = ready.and_then(|r| r.2);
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
        let setup = |result: &mut Value, outbound: bool| -> Result<()> {
            result["setup"] = json!({"schedule_task":meatbox_harness::webhook_task(
                    &account.account_id,&link),"next":"connect_return_route"});
            if outbound {
                let issue = json!({"context":ctx,"requestId":result["requestId"],
                    "revision":result["revision"]});
                result["setup"]["outbound"] = t3_binding::issue(conn, account, caller, &issue)?;
            }
            Ok(())
        };
        if name == "prepare_upload" {
            let input = json!({
                "explicitProject": args.get("project").cloned().unwrap_or(Value::Null),
                "project": mapped
            });
            let project = inbox::resolve(conn, account, caller, &input, "publish")?;
            if mapped.as_ref().is_some_and(|id| &project.project_id != id) {
                return Err(FORBIDDEN);
            }
            return blobs::prepare_mcp(conn, account, caller, &project, &args["files"]);
        }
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
            let ready = bound_project
                .as_ref()
                .is_some_and(|bound| project.as_ref().is_some_and(|p| &p.project_id == bound));
            if name == "context" {
                return Ok(
                    json!({"projects":projects::visible(conn,account,&caller.grants)?,
                    "resolvedProject":project,"ambiguous":project.is_none(),"threadLink":link,
                    "conversationId":cid,"consumerId":cid,"routeReady":ready,
                    "showRealAfterPreviews":account.show_real_after_previews(conn)?}),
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
            if input["presentation"].get("threadUrl").is_none()
                && link.parse::<meatbox_core::ThreadUrl>().is_ok()
            {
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
            if let Ok(request) =
                serde_json::from_value::<meatbox_core::DecisionRequest>(result["request"].clone())
            {
                let html_warnings = result["warnings"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|warning| {
                        let code = warning["code"].as_str()?;
                        let path = warning["path"].as_str()?.to_owned();
                        Some(match code {
                            "embedded_brief_images" => {
                                meatbox_core::html_brief::embedded_brief_images(path)
                            }
                            "linked_brief_images" => {
                                meatbox_core::html_brief::linked_brief_images(path)
                            }
                            _ => return None,
                        })
                    })
                    .collect::<Vec<_>>();
                result["warnings"] = json!(
                    meatbox_core::AuthoringDiagnostics::collect(&request, html_warnings).warnings
                );
            }
            if check {
                return Ok(json!({"pass":true,"issues":[],"resolvedProject":project,
                "warnings":result.get("warnings").cloned().unwrap_or_else(|| warnings(&result)),
                "attachments":result["request"]["evidence"]["attachments"],
                "routeReady":ready}));
            }
            let rid = result["requestId"].as_str().ok_or(INTERNAL)?.to_owned();
            if result["replayed"] == true && !owns(&rid)? {
                return Err(FORBIDDEN);
            }
            conn.execute(
                "INSERT OR IGNORE INTO t3_installation_requests VALUES (?,?,?)",
                params![self.installation, rid, origin],
            )?;
            if result["published"] == false && result["state"] == "staged" {
                if ready {
                    let revision = json!({"revision":result["revision"]});
                    let mut published =
                        inbox::publish_request(conn, account, caller, rid, revision, None)?;
                    if let Ok(request) = serde_json::from_value::<meatbox_core::DecisionRequest>(
                        published["request"].clone(),
                    ) {
                        published["warnings"] = json!(
                            meatbox_core::AuthoringDiagnostics::collect(
                                &request,
                                blobs::html_brief_warnings(conn, account, &request)
                            )
                            .warnings
                        );
                    }
                    return Ok(published);
                }
                setup(&mut result, origin.is_some())?;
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
            "revise" => {
                let mut result =
                    inbox::revise_request(conn, account, caller, &rid, args, Some(files))?;
                let request: meatbox_core::DecisionRequest =
                    serde_json::from_value(result["request"].clone()).map_err(|_| INTERNAL)?;
                result["warnings"] = json!(
                    meatbox_core::AuthoringDiagnostics::collect(
                        &request,
                        blobs::html_brief_warnings(conn, account, &request)
                    )
                    .warnings
                );
                if result["state"] == "staged" {
                    let outbound = !self
                        .t3_projects(result["projectId"].as_str().ok_or(INTERNAL)?)?
                        .is_empty();
                    setup(&mut result, outbound)?;
                }
                Ok(result)
            }
            "cancel" => {
                if let Some(next) = args["replacementRequestId"].as_str() {
                    if args["handledElsewhere"] == true {
                        return Err(INVALID);
                    }
                    if !owns(next)? {
                        return Err(FORBIDDEN);
                    }
                }
                let mut input = args.clone();
                input.as_object_mut().ok_or(INVALID)?.remove("context");
                inbox::cancel_request(conn, account, caller, &rid, &input)
            }
            "get" => {
                let mut detail = inbox::request_detail(conn, account, caller, rid.clone())?;
                if let Some(event) = args["eventId"].as_str() {
                    detail["event"] = events::detail_for(conn, account, caller, event, Some(&rid))?;
                }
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
            _ => Err(INVALID),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::valid;
    use serde_json::json;

    #[test]
    fn valid_schema_decisions() {
        let file_schema = json!({"type":"object","additionalProperties":false,
            "required":["digest","byteSize","mediaType"],
            "properties":{"digest":{"type":"string","minLength":1},
            "byteSize":{"type":"integer","minimum":0},
            "mediaType":{"type":"string","minLength":1}}});
        let cases = [
            (json!(0), json!({"type":"integer","minimum":1}), false),
            (json!(1), json!({"type":"integer","minimum":1}), true),
            (json!(-1), json!({"type":"integer","minimum":0}), false),
            (json!(0), json!({"type":"integer","minimum":0}), true),
            (json!(0), json!({"type":"integer"}), true),
            (json!(2), json!({"type":"integer"}), true),
            (json!("2"), json!({"type":"integer"}), false),
            (json!([]), json!({"type":"array","minItems":1}), false),
            (
                json!({"digest":"sha256:x","byteSize":1}),
                file_schema.clone(),
                false,
            ),
            (
                json!({"digest":"sha256:x","byteSize":1,"mediaType":""}),
                file_schema.clone(),
                false,
            ),
            (
                json!({"digest":"sha256:x","byteSize":1,"mediaType":"image/png","extra":1}),
                file_schema.clone(),
                false,
            ),
            (
                json!({"digest":"sha256:x","byteSize":0,"mediaType":"image/png"}),
                file_schema,
                true,
            ),
            (
                json!("ok"),
                json!({"anyOf":[{"type":"integer"},{"type":"string"}]}),
                true,
            ),
        ];
        for (value, schema, expected) in cases {
            assert_eq!(valid(&value, &schema), expected, "{value} against {schema}");
        }
    }
}
