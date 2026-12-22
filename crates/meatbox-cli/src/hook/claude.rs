use super::*;
use serde::Deserialize;
use std::{
    fs,
    time::{Duration, Instant},
};

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase")]
struct Input {
    hook_event_name: Option<String>,
    stop_hook_active: Option<bool>,
    last_assistant_message: Option<String>,
    transcript_path: Option<PathBuf>,
    agent_id: Option<String>,
    agent_type: Option<String>,
}

fn truthy(name: &str) -> bool {
    env::var(name)
        .ok()
        .is_some_and(|v| matches!(v.to_ascii_lowercase().as_str(), "1" | "true" | "yes"))
}
fn transcript_has_request(path: Option<&PathBuf>, after: Option<&str>) -> bool {
    let Some(path) = path else { return false };
    let Ok(data) = fs::read_to_string(path) else {
        return false;
    };
    let mut after_user = false;
    for line in data.lines() {
        let Ok(value) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let role = value["message"]["role"]
            .as_str()
            .or(value["role"].as_str())
            .unwrap_or("");
        if role == "user" {
            after_user = true;
            continue;
        }
        if !after_user {
            continue;
        }
        let rendered = value.to_string();
        if (rendered.contains("mcp__meatbox__ask")
            || rendered.contains("meatbox ask")
            || rendered.contains("request-permission"))
            && (rendered.contains("requestId") || rendered.contains("request_id"))
        {
            return true;
        }
        if let Some(id) = after {
            if value.to_string().contains(id) {
                return true;
            }
        }
    }
    false
}
fn has_request(client: &Client, input: &Input, reply: &str) -> bool {
    if transcript_has_request(input.transcript_path.as_ref(), None) {
        return true;
    }
    let Ok(rows) = client.get("/v1/requests") else {
        return false;
    };
    let rows = rows["requests"]
        .as_array()
        .or(rows.as_array())
        .cloned()
        .unwrap_or_default();
    let link = env::var("T3CODE_THREAD_ID").ok().map(|thread| {
        format!(
            "t3-thread://v2/{}/{}",
            env::var("T3CODE_ENVIRONMENT_ID").unwrap_or_else(|_| "local".into()),
            thread.strip_prefix("thread:").unwrap_or(&thread)
        )
    });
    rows.into_iter().any(|row| {
        let kind = row["interactionKind"]
            .as_str()
            .or(row["interaction"]["kind"].as_str())
            .unwrap_or("");
        let state = row["state"].as_str().unwrap_or("");
        if kind == "artifact" || state == "reference" {
            return false;
        }
        if judge::references(reply)
            .iter()
            .any(|id| row["requestId"].as_str() == Some(id))
        {
            return true;
        }
        if let Some(link) = &link {
            return row["verifiedConversationLink"] == *link
                || row["threadUrl"] == *link
                || row["conversationId"] == *link;
        }
        true
    })
}

pub fn check(client: &Client) -> Result<Value> {
    let input: Input = match serde_json::from_reader(io::stdin().lock()) {
        Ok(input) => input,
        Err(_) => return Ok(Value::Null),
    };
    let state = load_state();
    if truthy("MEATBOX_HOOK_DISABLED")
        || state.disabled
        || input.stop_hook_active.unwrap_or(false)
        || input
            .hook_event_name
            .as_deref()
            .is_some_and(|v| v != "Stop")
        || input.agent_id.as_deref().is_some_and(|v| !v.is_empty())
        || input.agent_type.as_deref().is_some_and(|v| !v.is_empty())
        || env::var("T3CODE_THREAD_ID")
            .ok()
            .is_some_and(|v| v.starts_with("thread:delegated-task:"))
        || env::var("CLAUDE_CODE_ENTRYPOINT").ok().as_deref() == Some("sdk-cli")
    {
        return Ok(Value::Null);
    }
    let Some(reply) = input
        .last_assistant_message
        .as_deref()
        .filter(|v| !v.trim().is_empty())
    else {
        return Ok(Value::Null);
    };
    if judge::classify(reply) != judge::Classification::UnfiledQuestion {
        return Ok(Value::Null);
    }
    if !client.has_account() {
        log_event("claude", "allow", "no_account");
        return Ok(Value::Null);
    }
    client.set_deadline(Some(Instant::now() + Duration::from_secs(2)));
    let evidence = has_request(client, &input, reply);
    client.set_deadline(None);
    if evidence {
        return Ok(Value::Null);
    }
    let mut reason="Your reply asked the owner a question without a Meatbox request. File the decision with the Meatbox MCP tools or meatbox CLI now, then send one short line with the Meatbox link without repeating your earlier reply.".to_owned();
    let mut output = json!({"decision":"block","reason":reason});
    if !state.first_notice_shown {
        reason.push_str(" (Meatbox check is on by default; turn off with: meatbox hook off)");
        output["reason"] = json!(reason);
        output["systemMessage"]=json!("Meatbox held this turn because the reply asked a question without a Meatbox request. Turn this check off with: meatbox hook off");
        let mut next = state;
        next.first_notice_shown = true;
        let _ = save_state(&next);
    }
    log_event("claude", "hold", "unfiled_question");
    Ok(output)
}
