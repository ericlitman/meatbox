use super::*;
use meatbox_harness::{owner_for, HarnessAdapter, T3HarnessAdapter};
use std::time::Duration;
use time::{format_description::well_known::Rfc3339, OffsetDateTime};

const REASON: &str = "Your reply asked the owner a question without a Meatbox request. File the decision with the Meatbox MCP tools or meatbox CLI now, then send one short line with the Meatbox link without repeating your earlier reply.";
const TURN_OFF: &str = "Turn this check off with: meatbox hook off";

#[derive(Deserialize, Default)]
#[serde(default)]
struct Input {
    hook_event_name: Option<String>,
    stop_hook_active: bool,
    last_assistant_message: Option<String>,
    transcript_path: Option<PathBuf>,
    agent_id: Option<String>,
}

fn blocks<'a>(line: &'a Value, kind: &'a str) -> impl Iterator<Item = &'a Value> {
    line["message"]["content"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(move |block| block["type"] == kind)
}

fn current_turn(path: Option<&PathBuf>) -> Vec<Value> {
    let Some(data) = path.and_then(|path| fs::read_to_string(path).ok()) else {
        return Vec::new();
    };
    let lines: Vec<Value> = data
        .lines()
        .filter_map(|line| serde_json::from_str(line).ok())
        .collect();
    let start = lines.iter().rposition(|line| {
        line["message"]["role"] == "user"
            && line["isMeta"] != true
            && blocks(line, "tool_result").next().is_none()
    });
    start.map_or_else(Vec::new, |start| lines[start..].to_vec())
}

fn files_request(tool: &Value) -> bool {
    let input = &tool["input"];
    match tool["name"].as_str().unwrap_or("") {
        "Bash" => input["command"].as_str().is_some_and(|command| {
            command.contains("meatbox")
                && command
                    .split_whitespace()
                    .any(|word| matches!(word, "ask" | "request-permission"))
        }),
        name => {
            name.to_ascii_lowercase().contains("meatbox")
                && name.ends_with("__ask")
                && input["manifest"]["interaction"]["kind"] != "artifact"
        }
    }
}

fn filed_in_turn(turn: &[Value]) -> bool {
    let filed: Vec<&Value> = turn
        .iter()
        .flat_map(|line| blocks(line, "tool_use"))
        .filter(|tool| files_request(tool))
        .map(|tool| &tool["id"])
        .collect();
    turn.iter()
        .flat_map(|line| blocks(line, "tool_result"))
        .any(|result| {
            filed.contains(&&result["tool_use_id"])
                && result["is_error"] != true
                && result["content"].to_string().contains("req_")
        })
}

fn timestamp(value: &Value) -> Option<OffsetDateTime> {
    OffsetDateTime::parse(value.as_str()?, &Rfc3339).ok()
}

fn has_request(client: &Client, turn: &[Value], reply: &str) -> Result<bool> {
    if filed_in_turn(turn) {
        return Ok(true);
    }
    let response = client.get("/v1/requests")?;
    let rows = response["requests"]
        .as_array()
        .ok_or("Missing request list")?;
    let artifact = |row: &Value| row["interactionKind"] == "artifact";
    if judge::references(reply).iter().any(|id| {
        !rows
            .iter()
            .any(|row| row["requestId"] == *id && artifact(row))
    }) {
        return Ok(true);
    }
    let Some(link) = T3HarnessAdapter::from_env().verify_deep_link() else {
        return Ok(false);
    };
    let owner = json!(owner_for(&link));
    let started = turn
        .first()
        .and_then(|line| timestamp(&line["timestamp"]))
        .map_or_else(
            || OffsetDateTime::now_utc() - Duration::from_secs(300),
            |at| at - Duration::from_secs(5),
        );
    Ok(rows.iter().any(|row| {
        !artifact(row)
            && (row["threadUrl"] == link
                || row["verifiedConversationLink"] == link
                || row["conversationId"] == owner)
            && timestamp(&row["receivedAt"]).is_some_and(|at| at >= started)
    }))
}

fn exempt(input: &Input, state: &HookState) -> bool {
    let set = |name| env::var(name).unwrap_or_default();
    state.disabled
        || state.claude.is_none()
        || matches!(
            set("MEATBOX_HOOK_DISABLED").to_ascii_lowercase().as_str(),
            "1" | "true" | "yes"
        )
        || input.stop_hook_active
        || input.hook_event_name.as_deref() != Some("Stop")
        || input.agent_id.is_some()
        || set("CLAUDE_CODE_ENTRYPOINT") == "sdk-cli"
        || set("T3CODE_THREAD_ID").starts_with("thread:delegated-task:")
}

pub fn check(client: &Client) -> Value {
    let Ok(input) = serde_json::from_reader::<_, Input>(io::stdin().lock()) else {
        return Value::Null;
    };
    let mut state = load_state();
    let reply = input.last_assistant_message.as_deref().unwrap_or("");
    if exempt(&input, &state) || !judge::asks_owner(reply) {
        return Value::Null;
    }
    if !client.has_account() {
        log_event("allow", "no_account");
        return Value::Null;
    }
    let deadline = Instant::now() + Duration::from_secs(2);
    client.set_deadline(Some(deadline));
    let turn = current_turn(input.transcript_path.as_ref());
    match has_request(client, &turn, reply) {
        Ok(true) => Value::Null,
        Err(_) => {
            let late = Instant::now() + Duration::from_millis(100) >= deadline;
            log_event(
                "allow",
                if late {
                    "timeout"
                } else {
                    "server_unavailable"
                },
            );
            Value::Null
        }
        Ok(false) => {
            log_event("hold", "unfiled_question");
            let mut output = json!({"decision":"block","reason":REASON});
            if !state.first_notice_shown {
                output["reason"] = json!(format!("{REASON} Tell the owner once: Meatbox added this check and it is on by default. {TURN_OFF}"));
                output["systemMessage"] = json!(format!("Meatbox held this turn because the reply asked a question without a Meatbox request. {TURN_OFF}"));
                state.first_notice_shown = true;
                let _ = save_state(&state);
            }
            output
        }
    }
}
