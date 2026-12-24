use super::*;
use settings::Harness;

const REASON: &str = "Ask the user through the meatbox skill or Meatbox MCP tools instead of this tool. If Meatbox is unavailable, ask in chat.";

#[derive(Deserialize)]
struct ClaudeCall {
    tool_name: String,
    #[serde(default)]
    agent_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AntigravityCall {
    tool_call: AntigravityTool,
    #[serde(default)]
    conversation_id: Option<String>,
    #[serde(default)]
    root_conversation_id: Option<String>,
}

#[derive(Deserialize)]
struct AntigravityTool {
    name: String,
}

fn main_agent_asks(harness: Harness, input: impl Read) -> serde_json::Result<bool> {
    Ok(match harness {
        Harness::Claude => {
            let call: ClaudeCall = serde_json::from_reader(input)?;
            call.tool_name == "AskUserQuestion" && call.agent_id.unwrap_or_default().is_empty()
        }
        Harness::Antigravity => {
            let call: AntigravityCall = serde_json::from_reader(input)?;
            let root = call.root_conversation_id.unwrap_or_default();
            call.tool_call.name == "ask_question"
                && (root.is_empty() || Some(root) == call.conversation_id)
        }
    })
}

fn exempt(harness: Harness, state: &HookState) -> bool {
    let set = |name| env::var(name).unwrap_or_default();
    let thread_id = set("T3CODE_THREAD_ID");
    state.disabled
        || !state.hooks.contains_key(&harness)
        || matches!(
            set("MEATBOX_HOOK_DISABLED").to_ascii_lowercase().as_str(),
            "1" | "true" | "yes"
        )
        || set("CLAUDE_CODE_ENTRYPOINT") == "sdk-cli"
        || thread_id.starts_with("thread:delegated-task:")
        || thread_id.starts_with("workflow:")
}

fn redirects(harness: Harness, client: &Client) -> bool {
    if !main_agent_asks(harness, io::stdin().lock()).unwrap_or(false)
        || exempt(harness, &load_state())
    {
        return false;
    }
    let ready = client.has_account();
    if ready {
        log_event(harness.key(), "redirect", "native_question_tool");
    } else {
        log_event(harness.key(), "allow", "no_account");
    }
    ready
}

pub fn run(harness: Harness, client: &Client) -> Value {
    match (harness, redirects(harness, client)) {
        (Harness::Claude, false) => Value::Null,
        (Harness::Claude, true) => json!({"hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": REASON
        }}),
        (Harness::Antigravity, false) => json!({"decision": "allow"}),
        (Harness::Antigravity, true) => json!({"decision": "deny", "reason": REASON}),
    }
}
