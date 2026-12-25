use super::*;
use meatbox_core::{EventEnvelope, EventPayload};
use meatbox_harness::{RouteRecord, T3HarnessAdapter};
use std::{
    path::Path,
    process::{Command, Stdio},
};

fn signal(input: &Value, env: &str, grant: Option<&Path>) -> Result<bool> {
    if let Some(path) = grant {
        use std::os::unix::fs::PermissionsExt;
        let file = std::fs::File::open(path)?;
        let metadata = file.metadata()?;
        if !metadata.is_file() || metadata.permissions().mode() & 0o077 != 0 {
            return Err("use a private T3 grant file".into());
        }
        let grant = meatbox_server::t3_credentials::Grant::read(file).ok_or("invalid T3 grant")?;
        let result = meatbox_server::workflow_signal(grant, env, input.clone())?;
        return match result["delivery"].as_str() {
            Some("delivered") => Ok(true),
            Some("buffered") => Ok(false),
            _ => Err("unknown T3 workflow result".into()),
        };
    }
    if T3HarnessAdapter::home_environment().as_deref() != Some(env) {
        return Err("wrong T3 home".into());
    }
    let address = if input.get("channel").is_some() {
        [
            "--workflow",
            field(input, "workflow")?,
            "--channel",
            field(input, "channel")?,
        ]
    } else {
        [
            "--run",
            field(input, "runId")?,
            "--wait",
            field(input, "wait")?,
        ]
    };
    let output = Command::new("t3")
        .args(["workflow", "signal", &input["value"].to_string()])
        .args(address)
        .args(["--id", field(input, "signalId")?])
        .stdin(Stdio::null())
        .output()?;
    if !output.status.success() {
        return Err("T3 workflow signal failed".into());
    }
    match std::str::from_utf8(&output.stdout)?.trim() {
        "Delivered." | "Already delivered." => Ok(true),
        "Kept until a run waits for it." => Ok(false),
        _ => Err("unknown T3 workflow result".into()),
    }
}

pub fn validate(
    client: &Client,
    record: &RouteRecord,
    event: &EventEnvelope,
) -> Result<Option<RequestId>> {
    record.validate()?;
    let route = record
        .t3_workflow
        .as_ref()
        .ok_or("workflow route required")?;
    let session = client.get("/v1/session")?;
    let id = events::request_of(event)?;
    let detail = requests::get(client, id)?;
    let request = &detail["request"];
    let identity = &request["identity"];
    if session["workflowEnvironmentId"] != route.environment_id
        || session["credentialKind"] != "publisher"
        || session["accountId"] != json!(record.account_scope)
        || identity["workspaceId"] != session["accountId"]
        || request["authority"]["publisherId"] != session["credentialId"]
        || session["credentialId"] != client.credential_id()?
        || !session["allowedProjectIds"]
            .as_array()
            .is_some_and(|ids| ids.contains(&identity["projectId"]))
        || identity["requestId"] != json!(id)
        || identity["conversationId"] != json!(record.conversation_id)
        || event.conversation_id != record.conversation_id
        || event.owner_consumer_id != record.route.owner_consumer_id
        || request["returnRoute"] != json!(record.route)
    {
        return Err("stale or unauthorized workflow signal".into());
    }
    let current = match &event.payload {
        EventPayload::Answer(answer) if answer.event_id == event.event_id => {
            if detail["outcome"]["eventId"] != json!(event.event_id) {
                return Ok(None);
            }
            request["revision"]["state"] == "answered"
                && detail["outcome"]["kind"] == "answered"
                && detail["outcome"]["submission"] == json!(answer.submission)
        }
        EventPayload::ClarificationQuestion(question) if route.accepts_questions => {
            let entry = detail["clarifications"]
                .as_array()
                .into_iter()
                .flatten()
                .find(|entry| entry["questionEventId"] == json!(event.event_id))
                .ok_or("stale or unauthorized workflow signal")?;
            let revision = &request["revision"];
            if !entry["reply"].is_null()
                || (revision["state"] != "waitingForReply" && revision["state"] != "open")
            {
                return Ok(None);
            }
            entry["question"] == json!(question)
                && revision["revision"]
                    .as_u64()
                    .is_some_and(|current| u64::from(question.base_revision) <= current)
        }
        _ => false,
    };
    if !current {
        return Err("stale or unauthorized workflow signal".into());
    }
    Ok(Some(id.clone()))
}

pub fn deliver(
    client: &Client,
    store: &AccountStore,
    record: &RouteRecord,
    event: &EventEnvelope,
    grant: Option<&Path>,
    lease: &Value,
    lease_seconds: u64,
) -> Result<Option<&'static str>> {
    let Some(request) = validate(client, record, event)? else {
        return Ok(None);
    };
    let route = record.t3_workflow.as_ref().ok_or("missing workflow")?;
    let mut input = json!({"action":"signal","signalId":event.event_id,
        "value":{"requestId":request,"eventId":event.event_id}});
    if let Some(channel) = &route.channel {
        input["workflow"] = json!(channel.workflow);
        input["channel"] = json!(channel.name);
    } else {
        input["runId"] = json!(route.run_id);
        input["wait"] = json!(route.wait_name);
    }
    let delivered = store.workflow_signal(
        record,
        event,
        input,
        time::OffsetDateTime::now_utc().unix_timestamp(),
        |saved| {
            events::change(
                client,
                event,
                "renew",
                json!({"leaseId":lease,"leaseSeconds":lease_seconds}),
            )
            .map_err(io::Error::other)?;
            signal(saved, &route.environment_id, grant).map_err(io::Error::other)
        },
    )?;
    Ok(Some(if delivered { "delivered" } else { "buffered" }))
}

pub fn finish(
    client: &Client,
    record: &RouteRecord,
    event: &EventEnvelope,
    lease: &Value,
    delivery: &str,
) -> Result<Value> {
    let mut ack = events::acknowledgement(event);
    ack["routeRevision"] = json!(record.route_version());
    ack["leaseId"] = lease.clone();
    ack["workflowDelivery"] = json!(delivery);
    events::change(client, event, "ack", ack)
}

pub fn confirm(client: &Client, record: &RouteRecord, event: &EventEnvelope) -> Result<Value> {
    let request = validate(client, record, event)?.ok_or("superseded workflow event")?;
    let path = format!("/v1/events/{}", segment(event.event_id.as_str()));
    let acknowledged = || -> Result<Option<Value>> {
        let current = client.get(&path)?;
        Ok((current["delivery"] == "acknowledged").then_some(current))
    };
    if let Some(current) = acknowledged()? {
        return Ok(current);
    }
    let result = client.post(
        "/v1/events/pull",
        json!({
            "workflowAnswers":true, "requestId":request, "state":"transportAccepted",
            "leaseSeconds":30, "limit":1, "waitSeconds":25
        }),
    )?;
    let raw = &result["events"][0];
    if raw["eventId"] == json!(event.event_id) {
        return finish(client, record, event, &raw["leaseId"], "confirmed");
    }
    acknowledged()?.ok_or_else(|| "buffered workflow signal unavailable".into())
}
