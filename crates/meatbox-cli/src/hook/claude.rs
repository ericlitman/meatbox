use super::*;
use serde::Deserialize;
use std::{
    fs,
    time::{Duration, Instant},
};
use time::OffsetDateTime;

#[derive(Deserialize, Default)]
#[serde(default)]
struct Input {
    hook_event_name: Option<String>,
    stop_hook_active: Option<bool>,
    last_assistant_message: Option<String>,
    transcript_path: Option<PathBuf>,
    cwd: Option<PathBuf>,
    agent_id: Option<String>,
    agent_type: Option<String>,
    session_id: Option<String>,
}

fn truthy(name: &str) -> bool {
    env::var(name)
        .ok()
        .is_some_and(|v| matches!(v.to_ascii_lowercase().as_str(), "1" | "true" | "yes"))
}

fn role(value: &Value) -> &str {
    value["message"]["role"]
        .as_str()
        .or(value["role"].as_str())
        .unwrap_or("")
}

fn is_tool_result(value: &Value) -> bool {
    value["type"] == "tool_result"
        || value["message"]["content"]
            .as_array()
            .is_some_and(|items| items.iter().any(|item| item["type"] == "tool_result"))
        || value["content"]
            .as_array()
            .is_some_and(|items| items.iter().any(|item| item["type"] == "tool_result"))
}

fn content_blocks<'a>(value: &'a Value, kind: &str) -> Vec<&'a Value> {
    let mut blocks = Vec::new();
    if value["type"] == kind {
        blocks.push(value);
    }
    for path in [["message", "content"], ["content", ""]] {
        let Some(items) = (if path[1].is_empty() {
            value[path[0]].as_array()
        } else {
            value[path[0]][path[1]].as_array()
        }) else {
            continue;
        };
        blocks.extend(items.iter().filter(|item| item["type"] == kind));
    }
    blocks
}

fn text_contains_request(value: &Value) -> bool {
    let rendered = value.to_string();
    rendered.contains("requestId") || rendered.contains("request_id")
}

fn eligible_tool_use(block: &Value) -> bool {
    let name = block["name"].as_str().unwrap_or("");
    if name == "mcp__meatbox__ask" {
        return block["input"]["interaction"]["kind"] != "artifact";
    }
    if name == "Bash" {
        let command = block["input"]["command"].as_str().unwrap_or("");
        return (command.contains("meatbox ask") || command.contains("request-permission"))
            && !command.contains("meatbox ready");
    }
    false
}

fn transcript_lines(path: Option<&PathBuf>) -> Option<Vec<Value>> {
    let path = path?;
    let data = fs::read_to_string(path).ok()?;
    Some(
        data.lines()
            .filter_map(|line| serde_json::from_str::<Value>(line).ok())
            .collect(),
    )
}

fn transcript_turn_start(lines: &[Value]) -> Option<OffsetDateTime> {
    lines
        .iter()
        .filter(|value| role(value) == "user" && !is_tool_result(value))
        .filter_map(|value| value["timestamp"].as_str())
        .filter_map(|value| {
            OffsetDateTime::parse(value, &time::format_description::well_known::Rfc3339).ok()
        })
        .next_back()
        .and_then(|value| value.checked_sub(time::Duration::seconds(5)))
}

fn transcript_has_request(lines: &[Value]) -> bool {
    let last_human = lines
        .iter()
        .enumerate()
        .filter(|(_, value)| role(value) == "user" && !is_tool_result(value))
        .map(|(index, _)| index)
        .next_back();
    let start = last_human.map_or(0, |index| index + 1);
    let mut pending = Vec::new();
    for value in &lines[start..] {
        for block in content_blocks(value, "tool_use") {
            if eligible_tool_use(block) {
                if let Some(id) = block["id"].as_str() {
                    pending.push(id.to_owned());
                } else if text_contains_request(block) {
                    pending.push(String::new());
                }
            }
        }
        for block in content_blocks(value, "tool_result") {
            if block["is_error"].as_bool().unwrap_or(false) {
                continue;
            }
            let id = block["tool_use_id"].as_str().unwrap_or("");
            if pending
                .iter()
                .any(|pending_id| pending_id == id || pending_id.is_empty())
                && text_contains_request(block)
                && !block["content"].to_string().contains("artifact")
            {
                return true;
            }
        }
    }
    false
}

#[derive(Debug, PartialEq, Eq)]
enum Evidence {
    Found,
    NotFound,
    Failed(&'static str),
}

fn failure_reason(error: &str) -> &'static str {
    let lower = error.to_ascii_lowercase();
    if lower.contains("deadline") || lower.contains("timeout") || lower.contains("timed out") {
        "timeout"
    } else if lower.contains("status") || lower.contains("http") || lower.contains("server error") {
        "server_error"
    } else {
        "server_unreachable"
    }
}

fn received_after(row: &Value, turn_start: Option<OffsetDateTime>) -> bool {
    let Some(received) = row["receivedAt"].as_str() else {
        return turn_start.is_none();
    };
    let Some(received) =
        OffsetDateTime::parse(received, &time::format_description::well_known::Rfc3339).ok()
    else {
        return turn_start.is_none();
    };
    turn_start.is_none_or(|start| received >= start)
}

fn has_request(client: &Client, input: &Input, reply: &str) -> Evidence {
    let lines = transcript_lines(input.transcript_path.as_ref());
    let turn_start = lines.as_deref().and_then(transcript_turn_start);
    if lines.as_deref().is_some_and(transcript_has_request) {
        return Evidence::Found;
    }
    let rows = match client.get("/v1/requests") {
        Ok(value) => value["requests"]
            .as_array()
            .or(value.as_array())
            .cloned()
            .unwrap_or_default(),
        Err(error) => return Evidence::Failed(failure_reason(&error.to_string())),
    };
    let references = judge::references(reply);
    let link = env::var("T3CODE_THREAD_ID").ok().map(|thread| {
        format!(
            "t3-thread://v2/{}/{}",
            env::var("T3CODE_ENVIRONMENT_ID").unwrap_or_else(|_| "local".into()),
            thread.strip_prefix("thread:").unwrap_or(&thread)
        )
    });
    for row in rows {
        let kind = row["interactionKind"]
            .as_str()
            .or(row["interaction"]["kind"].as_str())
            .unwrap_or("");
        let state = row["state"].as_str().unwrap_or("");
        if kind == "artifact" || state == "reference" {
            continue;
        }
        if references
            .iter()
            .any(|id| row["requestId"].as_str() == Some(id))
        {
            return Evidence::Found;
        }
        if let Some(link) = &link {
            let matches_link = row["verifiedConversationLink"] == *link
                || row["threadUrl"] == *link
                || row["conversationId"] == *link;
            if matches_link
                && matches!(state, "open" | "staged" | "waitingForReply")
                && received_after(&row, turn_start)
            {
                return Evidence::Found;
            }
        }
    }
    Evidence::NotFound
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
            .is_some_and(|value| value != "Stop")
        || input
            .agent_id
            .as_deref()
            .is_some_and(|value| !value.is_empty())
        || input
            .agent_type
            .as_deref()
            .is_some_and(|value| !value.is_empty())
        || env::var("T3CODE_THREAD_ID")
            .ok()
            .is_some_and(|value| value.starts_with("thread:delegated-task:"))
        || env::var("CLAUDE_CODE_ENTRYPOINT").ok().as_deref() == Some("sdk-cli")
    {
        return Ok(Value::Null);
    }
    let Some(reply) = input
        .last_assistant_message
        .as_deref()
        .filter(|value| !value.trim().is_empty())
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
    match evidence {
        Evidence::Found => Ok(Value::Null),
        Evidence::Failed(reason) => {
            log_event("claude", "allow", reason);
            Ok(Value::Null)
        }
        Evidence::NotFound => {
            let mut reason = "Your reply asked the owner a question without a Meatbox request. File the decision with the Meatbox MCP tools or meatbox CLI now, then send one short line with the Meatbox link without repeating your earlier reply.".to_owned();
            let mut output = json!({"decision":"block","reason":reason});
            if !state.first_notice_shown {
                reason
                    .push_str(" (Meatbox check is on by default; turn off with: meatbox hook off)");
                output["reason"] = json!(reason);
                output["systemMessage"] = json!("Meatbox held this turn because the reply asked a question without a Meatbox request. Turn this check off with: meatbox hook off");
                let mut next = state;
                next.first_notice_shown = true;
                let _ = save_state(&next);
            }
            log_event("claude", "hold", "unfiled_question");
            Ok(output)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{transcript_has_request, transcript_lines};

    #[test]
    fn transcript_evidence_pairs_tool_use_and_result_after_last_human_message() {
        let file = tempfile::NamedTempFile::new().unwrap();
        let body = [
            r#"{"message":{"role":"user"},"timestamp":"2026-12-22T10:00:00Z"}"#,
            r#"{"message":{"role":"assistant","content":[{"type":"tool_use","id":"old","name":"mcp__meatbox__ask","input":{"interaction":{"kind":"decision"}}}]} }"#,
            r#"{"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"old","content":"requestId old"}]}}"#,
            r#"{"message":{"role":"assistant","content":[{"type":"tool_use","id":"new","name":"mcp__meatbox__ask","input":{"interaction":{"kind":"decision"}}}]} }"#,
            r#"{"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"new","content":"requestId new"}]}}"#,
        ]
        .join("\n");
        std::fs::write(file.path(), body).unwrap();
        let path = file.path().to_path_buf();
        let lines = transcript_lines(Some(&path)).unwrap();
        assert!(transcript_has_request(&lines));
    }
}
