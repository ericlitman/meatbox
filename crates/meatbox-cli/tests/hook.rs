use rusqlite::Connection;
use serde_json::{json, Value};
use std::{
    fs,
    io::Write,
    os::unix::fs::{symlink, PermissionsExt},
    path::{Path, PathBuf},
    process::{Command, Output, Stdio},
};

const BINARY: &str = env!("CARGO_BIN_EXE_meatbox");
const RULE: &str = "When you need a decision, approval, or choice from the user, use the meatbox skill instead of asking in chat.";
const REASON: &str = "Ask the user through the meatbox skill or Meatbox MCP tools instead of this tool. If Meatbox is unavailable, ask in chat.";
const OTHER_HOOK: &str = r#"{"hooks":[{"type":"command","command":"say done"}]}"#;
const LEGACY_STOP: &str = r#"{"hooks":[{"command":"'/usr/local/bin/meatbox' hook check --claude || true","timeout":10,"type":"command"}]}"#;

#[derive(Clone, Copy, Debug, PartialEq)]
enum Harness {
    Claude,
    Antigravity,
}
use Harness::{Antigravity, Claude};

const HARNESSES: [Harness; 2] = [Claude, Antigravity];

impl Harness {
    fn key(self) -> &'static str {
        match self {
            Claude => "claude",
            Antigravity => "antigravity",
        }
    }

    fn group(self) -> &'static str {
        match self {
            Claude => "hooks",
            Antigravity => "meatbox",
        }
    }

    fn entry_for(self, binary: &str) -> Value {
        let (matcher, command) = match self {
            Claude => (
                "AskUserQuestion",
                format!("'{binary}' hook check --claude || true"),
            ),
            Antigravity => (
                "ask_question",
                format!("'{binary}' hook check --antigravity || echo '{{\"decision\":\"allow\"}}'"),
            ),
        };
        json!({"matcher":matcher,"hooks":[{"type":"command","command":command,"timeout":10}]})
    }

    fn entry(self) -> Value {
        self.entry_for(BINARY)
    }

    fn question(self) -> Value {
        match self {
            Claude => json!({
                "session_id": "session-demo",
                "hook_event_name": "PreToolUse",
                "tool_name": "AskUserQuestion",
                "tool_input": {"questions": [{"question": "Which layout?"}]}
            }),
            Antigravity => json!({
                "conversationId": "conversation-demo",
                "rootConversationId": "conversation-demo",
                "hookEventName": "PreToolUse",
                "toolCall": {"id": "call-demo", "name": "ask_question",
                    "args": {"question": "Which layout?"}}
            }),
        }
    }

    fn allow(self) -> Value {
        match self {
            Claude => Value::Null,
            Antigravity => json!({"decision": "allow"}),
        }
    }

    fn deny(self) -> Value {
        match self {
            Claude => json!({"hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": "deny",
                "permissionDecisionReason": REASON
            }}),
            Antigravity => json!({"decision": "deny", "reason": REASON}),
        }
    }

    fn template(self, text: &str) -> String {
        text.replace("GROUP", self.group())
    }
}

struct Home {
    dir: tempfile::TempDir,
    env: Vec<(&'static str, String)>,
}

impl Home {
    fn bare() -> Self {
        Self {
            dir: tempfile::tempdir().unwrap(),
            env: vec![],
        }
    }

    fn new() -> Self {
        let home = Self::bare();
        home.write(".claude.json", "{}");
        fs::create_dir_all(home.path(".gemini/antigravity-cli")).unwrap();
        home
    }

    fn with_settings(harness: Harness, text: &str) -> Self {
        let home = Self::new();
        home.put(harness, text);
        home
    }

    fn with_account() -> Self {
        let mut home = Self::new();
        home.env.push(("MEATBOX_URL", "http://127.0.0.1:9".into()));
        home.env.push(("MEATBOX_TOKEN", "synthetic".into()));
        home.run(&["install"]);
        home
    }

    fn path(&self, name: &str) -> PathBuf {
        self.dir.path().join(name)
    }

    fn read(&self, name: &str) -> String {
        fs::read_to_string(self.path(name)).unwrap()
    }

    fn write(&self, name: &str, text: &str) {
        let path = self.path(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, text).unwrap();
    }

    fn settings(&self, harness: Harness) -> PathBuf {
        self.path(match harness {
            Claude => ".claude/settings.json",
            Antigravity => ".gemini/config/hooks.json",
        })
    }

    fn text(&self, harness: Harness) -> String {
        fs::read_to_string(self.settings(harness)).unwrap()
    }

    fn json(&self, harness: Harness) -> Value {
        serde_json::from_str(&self.text(harness)).unwrap()
    }

    fn put(&self, harness: Harness, text: &str) {
        let path = self.settings(harness);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, text).unwrap();
    }

    fn log(&self) -> String {
        fs::read_to_string(self.path(".local/share/meatbox/hook.log")).unwrap_or_default()
    }

    fn spawn(&self, mut command: Command, stdin: &str) -> Output {
        let mut child = command
            .env_clear()
            .env("HOME", self.dir.path())
            .env("PATH", "/usr/bin:/bin")
            .envs(self.env.iter().map(|(name, value)| (name, value)))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let _ = child.stdin.take().unwrap().write_all(stdin.as_bytes());
        let output = child.wait_with_output().unwrap();
        assert!(output.status.success(), "{command:?} {output:?}");
        output
    }

    fn run_as(&self, binary: &Path, args: &[&str], stdin: &str) -> Value {
        let mut command = Command::new(binary);
        command.args(args);
        serde_json::from_slice(&self.spawn(command, stdin).stdout).unwrap()
    }

    fn run(&self, args: &[&str]) -> Value {
        self.run_as(Path::new(BINARY), args, "")
    }

    fn install(&self, harness: Harness) -> String {
        self.run(&["install"])[format!("{}Hook", harness.key())]["status"]
            .as_str()
            .unwrap()
            .to_owned()
    }

    fn check(&self, harness: Harness, stdin: &str) -> Value {
        let flag = format!("--{}", harness.key());
        self.run_as(Path::new(BINARY), &["hook", "check", &flag], stdin)
    }

    fn enabled(&self) -> [bool; 2] {
        let status = self.run(&["hook", "status"]);
        let enabled = HARNESSES.map(|harness| status[harness.key()]["enabled"] == true);
        assert_eq!(status["enabled"], enabled.contains(&true));
        enabled
    }
}

fn report(output: &Value, harness: Harness) -> &Value {
    output
        .get(format!("{}Hook", harness.key()))
        .unwrap_or(&output[harness.key()])
}

#[test]
fn a_fresh_install_adds_the_hooks_and_the_rule_and_nothing_else() {
    let home = Home::new();
    let instructions = [
        ".claude/CLAUDE.md",
        ".codex/AGENTS.md",
        ".gemini/GEMINI.md",
        ".gemini/config/GEMINI.md",
    ];
    for name in instructions {
        home.write(name, "Mine.\r\n");
    }
    let output = home.run(&["install"]);
    for harness in HARNESSES {
        assert_eq!(report(&output, harness)["status"], "enabled");
        assert_eq!(
            report(&output, harness)["disableCommand"],
            "meatbox hook off"
        );
        assert_eq!(
            home.json(harness),
            json!({harness.group(): {"PreToolUse": [harness.entry()]}})
        );
        assert!(!home.text(harness).contains("Stop"));
    }
    assert_eq!(home.read(".claude/rules/meatbox.md"), format!("{RULE}\n"));
    assert_eq!(output["rule"]["status"], "installed");
    assert_eq!(output["rule"]["line"], RULE);
    let message = output["rule"]["message"].as_str().unwrap();
    assert!(message.contains("AGENTS.md") && message.contains("GEMINI.md"));
    for name in instructions {
        assert_eq!(home.read(name), "Mine.\r\n", "{name}");
    }
    let again = home.run(&["install"]);
    assert_eq!(again["rule"]["status"], "already_installed");
    for harness in HARNESSES {
        assert_eq!(report(&again, harness)["status"], "already_enabled");
    }
}

#[test]
fn a_harness_can_be_installed_later() {
    let home = Home::bare();
    for _ in 0..3 {
        let output = home.run(&["install"]);
        assert_eq!(output["rule"]["status"], "skipped_not_installed");
        for harness in HARNESSES {
            assert_eq!(report(&output, harness)["status"], "skipped_not_installed");
            assert!(!home.settings(harness).exists());
        }
        assert!(!home.path(".claude/rules").exists());
    }
    home.write(".claude.json", "{}");
    assert_eq!(home.install(Claude), "enabled");
    assert_eq!(home.install(Antigravity), "skipped_not_installed");
    assert_eq!(home.read(".claude/rules/meatbox.md"), format!("{RULE}\n"));
    home.write(".gemini/config/mcp_config.json", "{}");
    assert_eq!(home.install(Antigravity), "enabled");
}

fn legacy_state(disabled: bool, file: bool, hooks: bool, stop: bool) -> String {
    format!(
        "{{\"disabled\":{disabled},\"firstNoticeShown\":false,\"claude\":{{\"settingsPath\":\"$HOME/.claude/settings.json\",\"createdFile\":{file},\"createdHooksObject\":{hooks},\"createdStopArray\":{stop},\"entry\":{LEGACY_STOP}}}}}"
    )
}

fn legacy_home(settings: Option<&str>, state: Option<String>) -> Home {
    let home = Home::new();
    if let Some(settings) = settings {
        home.put(Claude, &settings.replace("LEGACY", LEGACY_STOP));
    }
    if let Some(state) = state {
        let state = state.replace("$HOME", home.dir.path().to_str().unwrap());
        home.write(".local/share/meatbox/hook.json", &state);
    }
    home
}

#[test]
fn an_upgrade_replaces_only_the_legacy_stop_entry() {
    let recorded = |file, hooks, stop| Some(legacy_state(false, file, hooks, stop));
    let rows = [
        (
            "{\n  \"hooks\": {\n    \"Stop\": [LEGACY]\n  }\n}\n",
            recorded(true, true, true),
            "{\n  \n\"hooks\":{\"PreToolUse\":[ENTRY]}}\n",
            None,
        ),
        (
            "{\n  \"model\": \"opus\"\n,\"hooks\":{\"Stop\":[LEGACY]}}\n",
            recorded(false, true, true),
            "{\n  \"model\": \"opus\"\n,\"hooks\":{\"PreToolUse\":[ENTRY]}}\n",
            Some("{\n  \"model\": \"opus\"\n}\n"),
        ),
        (
            "{\"hooks\":{\"Stop\":[LEGACY]}}",
            recorded(false, false, true),
            "{\"hooks\":{\"PreToolUse\":[ENTRY]}}",
            Some("{\"hooks\":{}}"),
        ),
        (
            "{\"hooks\":{\"Stop\":[LEGACY]}}",
            recorded(false, false, false),
            "{\"hooks\":{\"Stop\":[],\"PreToolUse\":[ENTRY]}}",
            Some("{\"hooks\":{\"Stop\":[]}}"),
        ),
        (
            "{\n  \"hooks\": {\n    \"Stop\": [\n      OTHER,LEGACY\n    ]\n  }\n}\n",
            recorded(false, false, false),
            "{\n  \"hooks\": {\n    \"Stop\": [\n      OTHER\n    ]\n  ,\"PreToolUse\":[ENTRY]}\n}\n",
            Some("{\n  \"hooks\": {\n    \"Stop\": [\n      OTHER\n    ]\n  }\n}\n"),
        ),
        (
            "{\"hooks\":{\"Stop\":[OTHER,LEGACY, OTHER]}}",
            recorded(false, false, false),
            "{\"hooks\":{\"Stop\":[OTHER,OTHER],\"PreToolUse\":[ENTRY]}}",
            Some("{\"hooks\":{\"Stop\":[OTHER,OTHER]}}"),
        ),
        (
            "{\"hooks\":{\"PreToolUse\":[OTHER],\"Stop\":[LEGACY]}}",
            recorded(false, false, true),
            "{\"hooks\":{\"PreToolUse\":[OTHER,ENTRY]}}",
            Some("{\"hooks\":{\"PreToolUse\":[OTHER]}}"),
        ),
        (
            "{\n  \"model\": \"opus\"\n,\"hooks\":{\"Stop\":[LEGACY]}}\n",
            None,
            "{\n  \"model\": \"opus\"\n,\"hooks\":{\"Stop\":[],\"PreToolUse\":[ENTRY]}}\n",
            Some("{\n  \"model\": \"opus\"\n,\"hooks\":{\"Stop\":[]}}\n"),
        ),
    ];
    let entry = Claude.entry().to_string();
    for (legacy, state, upgraded, restored) in rows {
        let home = legacy_home(Some(&legacy.replace("OTHER", OTHER_HOOK)), state);
        assert_eq!(home.install(Claude), "enabled", "{legacy}");
        let upgraded = upgraded
            .replace("OTHER", OTHER_HOOK)
            .replace("ENTRY", &entry);
        assert_eq!(home.text(Claude), upgraded);
        assert_eq!(home.install(Claude), "already_enabled", "{legacy}");
        assert_eq!(home.text(Claude), upgraded);
        home.run(&["uninstall"]);
        let restored = restored.map(|text| text.replace("OTHER", OTHER_HOOK));
        assert_eq!(
            fs::read_to_string(home.settings(Claude)).ok(),
            restored,
            "{legacy}"
        );
    }
}

#[test]
fn a_legacy_entry_removed_by_hand_stays_removed_for_claude_only() {
    let home = legacy_home(Some("{}"), Some(legacy_state(false, false, true, true)));
    for _ in 0..2 {
        assert_eq!(home.install(Claude), "skipped_removed");
        assert_eq!(home.text(Claude), "{}");
        assert_eq!(home.enabled(), [false, true]);
    }
    assert_eq!(home.run(&["hook", "on"])["claude"]["status"], "enabled");
    assert_eq!(home.enabled(), [true, true]);
    home.run(&["uninstall"]);
    assert_eq!(home.text(Claude), "{}");
}

#[test]
fn a_legacy_entry_in_a_shared_group_is_reported_and_inert() {
    let shared = format!(
        "{{\"hooks\":{{\"Stop\":[{}]}}}}",
        LEGACY_STOP.replace("}]}", "},{\"type\":\"command\",\"command\":\"say done\"}]}")
    );
    let home = legacy_home(Some(&shared), Some(legacy_state(false, false, true, true)));
    let output = home.run(&["install"]);
    assert_eq!(output["claudeHook"]["status"], "skipped_modified");
    assert_eq!(output["claudeHook"]["entryRemains"], true);
    assert_eq!(home.text(Claude), shared);
    let stop = json!({"hook_event_name": "Stop", "last_assistant_message": "Which layout?"});
    assert!(home.check(Claude, &stop.to_string()).is_null());
    let output = home.run(&["uninstall"]);
    assert_eq!(output["claudeHook"]["entryRemains"], true);
    assert_eq!(home.text(Claude), shared);
}

#[test]
fn a_legacy_off_lasts_until_it_is_turned_on() {
    let original = "{\n  \"model\": \"opus\"\n}\n";
    for (settings, state) in [
        (Some(original), legacy_state(true, false, true, true)),
        (None, legacy_state(true, true, true, true)),
    ] {
        let home = legacy_home(settings, Some(state));
        assert_eq!(home.install(Claude), "disabled");
        assert_eq!(home.install(Antigravity), "disabled");
        assert_eq!(
            fs::read_to_string(home.settings(Claude)).ok().as_deref(),
            settings
        );
        home.run(&["hook", "on"]);
        assert_eq!(home.enabled(), [true, true]);
        assert_eq!(
            home.json(Claude)["hooks"],
            json!({"PreToolUse": [Claude.entry()]})
        );
        home.run(&["uninstall"]);
        assert_eq!(
            fs::read_to_string(home.settings(Claude)).ok().as_deref(),
            settings
        );
    }
    let home = legacy_home(
        Some("{\"hooks\":{\"Stop\":[LEGACY]}}"),
        Some(legacy_state(true, false, false, true)),
    );
    assert_eq!(home.install(Claude), "disabled");
    assert_eq!(home.text(Claude), "{\"hooks\":{}}");
}

#[test]
fn a_native_question_is_redirected_when_an_account_is_configured() {
    for harness in HARNESSES {
        let home = Home::with_account();
        let question = harness.question().to_string();
        assert_eq!(home.check(harness, &question), harness.deny());
        let row: Value = serde_json::from_str(home.log().trim()).unwrap();
        assert_eq!(row["agent"], harness.key());
        assert_eq!(row["outcome"], "redirect");
        assert_eq!(row["reason"], "native_question_tool");
        assert_eq!(row.as_object().unwrap().len(), 4);
        assert!(!home.log().contains("layout"));
    }
}

#[test]
fn every_other_call_is_allowed() {
    for harness in HARNESSES {
        let question = harness.question().to_string();
        let home = Home::new();
        home.run(&["install"]);
        assert_eq!(home.check(harness, &question), harness.allow());
        assert!(home.log().contains("no_account"));

        let home = Home::with_account();
        let subagent = match harness {
            Claude => json!({"agent_id": "agent-demo"}),
            Antigravity => json!({"rootConversationId": "conversation-root"}),
        };
        let other_tool = match harness {
            Claude => json!({"tool_name": "Bash"}),
            Antigravity => json!({"toolCall": {"name": "run_command"}}),
        };
        for change in [subagent, other_tool] {
            let mut input = harness.question();
            let fields = change.as_object().unwrap().clone();
            input.as_object_mut().unwrap().extend(fields);
            let output = home.check(harness, &input.to_string());
            assert_eq!(output, harness.allow(), "{change}");
        }
        let stop = json!({"hook_event_name": "Stop", "last_assistant_message": "Which layout?"});
        for input in [&stop.to_string(), "{", ""] {
            assert_eq!(home.check(harness, input), harness.allow(), "{input}");
        }
        for (name, value) in [
            ("CLAUDE_CODE_ENTRYPOINT", "sdk-cli"),
            ("MEATBOX_HOOK_DISABLED", "1"),
            ("T3CODE_THREAD_ID", "thread:delegated-task:demo"),
            ("T3CODE_THREAD_ID", "workflow:demo"),
        ] {
            let mut home = Home::with_account();
            home.env.push((name, value.into()));
            assert_eq!(home.check(harness, &question), harness.allow(), "{name}");
            assert!(home.log().is_empty(), "{name}");
        }
        assert_eq!(home.check(harness, &question), harness.deny());
        home.run(&["hook", "off"]);
        assert_eq!(home.check(harness, &question), harness.allow());
    }
}

#[test]
fn only_a_marked_workflow_step_is_allowed_on_a_linked_host() {
    let table = "CREATE TABLE orchestration_v2_projection_threads(
        thread_id TEXT PRIMARY KEY, payload_json TEXT NOT NULL);";
    let thread = |payload: &str| {
        format!(
            "{table} INSERT INTO orchestration_v2_projection_threads
            VALUES('mcp:launch:demo', '{payload}');"
        )
    };
    let person = json!({"createdBy": "agent", "creationSource": "mcp", "lineage": {
        "parentThreadId": null, "relationshipToParent": null, "rootThreadId": "mcp:launch:demo"
    }});
    let records = [
        (thread(r#"{"lineage":{"workflowStep":true}}"#), true),
        (thread(&person.to_string()), false),
        (thread(r#"{"lineage":{},"delegatedFrom":{}}"#), false),
        (thread(r#"{"lineage":{"workflowStep":false}}"#), false),
        (thread("{"), false),
        (table.to_owned(), false),
        (String::new(), false),
    ];
    for harness in HARNESSES {
        let question = harness.question().to_string();
        let linked_host = || {
            let mut home = Home::with_account();
            let t3 = home.path("t3");
            fs::create_dir_all(t3.join("userdata")).unwrap();
            home.env.push(("T3CODE_HOME", t3.to_str().unwrap().into()));
            home.env
                .push(("T3CODE_THREAD_ID", "mcp:launch:demo".into()));
            home
        };
        for (record, allowed) in &records {
            let home = linked_host();
            let t3 = Connection::open(home.path("t3/userdata/statev2.sqlite")).unwrap();
            t3.execute_batch(&format!(
                "PRAGMA journal_mode = WAL; {record} BEGIN IMMEDIATE; CREATE TABLE uncommitted(id);"
            ))
            .unwrap();
            let output = home.check(harness, &question);
            if *allowed {
                assert_eq!(output, harness.allow(), "{record}");
                assert!(home.log().is_empty(), "{record}");
            } else {
                assert_eq!(output, harness.deny(), "{record}");
            }
        }

        let home = linked_host();
        home.write("t3/userdata/statev2.sqlite", "not a database");
        assert_eq!(home.check(harness, &question), harness.deny());

        let home = linked_host();
        assert_eq!(home.check(harness, &question), harness.deny());
        assert!(!home.path("t3/userdata/statev2.sqlite").exists());
    }
}

#[test]
fn a_binary_that_is_older_or_gone_never_blocks_a_call() {
    for harness in HARNESSES {
        let home = Home::with_account();
        let entry = home.json(harness)[harness.group()]["PreToolUse"][0].clone();
        let command = entry["hooks"][0]["command"].as_str().unwrap();
        let output = |command: &str| {
            let mut shell = Command::new("/bin/sh");
            shell.args(["-c", command]);
            let output = home.spawn(shell, &harness.question().to_string());
            serde_json::from_slice(&output.stdout).unwrap_or(Value::Null)
        };
        assert_eq!(output(command), harness.deny());
        for replacement in ["/usr/bin/false", "/nonexistent/meatbox"] {
            let command = command.replace(BINARY, replacement);
            assert_eq!(output(&command), harness.allow(), "{replacement}");
        }
    }
}

#[test]
fn off_and_uninstall_restore_the_settings_exactly() {
    let settings = [
        "{}".to_owned(),
        "{\n  \"model\": \"opus\"\n}\n".into(),
        "{\r\n\t\"GROUP\": {}\r\n}\r\n".into(),
        "{\"GROUP\":{\"PreToolUse\":[]}}".into(),
        "{\"GROUP\":{\"Stop\":[]},\"env\":{\"A\":\"}\"}}".into(),
        format!(
            "{{\n  \"GROUP\": {{\n    \"PreToolUse\": [\n      {OTHER_HOOK}\n    ]\n  }}\n}}\n"
        ),
        "{\"GROUP\":{\"PreToolUse\":[]},\"GROUP\":{\"PreToolUse\":[]}}".into(),
    ];
    for harness in HARNESSES {
        for text in &settings {
            let text = harness.template(text);
            for command in [&["hook", "off"][..], &["uninstall"]] {
                let home = Home::with_settings(harness, &text);
                let path = home.settings(harness);
                fs::set_permissions(&path, fs::Permissions::from_mode(0o640)).unwrap();
                assert_eq!(home.install(harness), "enabled");
                assert_eq!(home.install(harness), "already_enabled");
                let entries = home.json(harness)[harness.group()]["PreToolUse"].clone();
                assert_eq!(entries.as_array().unwrap().last(), Some(&harness.entry()));
                home.run(command);
                assert_eq!(home.text(harness), text);
                let mode = fs::metadata(path).unwrap().permissions().mode();
                assert_eq!(mode & 0o777, 0o640);
            }
        }
    }
}

#[test]
fn a_settings_file_that_meatbox_created_is_removed() {
    let home = Home::new();
    for command in [&["hook", "off"][..], &["uninstall"]] {
        home.run(&["hook", "on"]);
        assert_eq!(home.enabled(), [true, true]);
        home.run(command);
        for harness in HARNESSES {
            assert!(!home.settings(harness).exists());
        }
    }
    assert!(!home.path(".local/share/meatbox/hook.json").exists());
}

#[test]
fn off_keeps_later_edits_and_leaves_no_empty_containers() {
    for harness in HARNESSES {
        let home = Home::with_settings(harness, "{\"model\":\"opus\"}");
        home.run(&["install"]);
        let mut settings = home.json(harness);
        settings["env"] = json!({"A": "1"});
        home.put(harness, &settings.to_string());
        home.run(&["hook", "off"]);
        assert_eq!(
            home.json(harness),
            json!({"model": "opus", "env": {"A": "1"}})
        );
    }
}

#[test]
fn an_upgrade_replaces_only_our_entry_and_keeps_the_link_it_was_run_through() {
    let other: Value = serde_json::from_str(OTHER_HOOK).unwrap();
    for harness in HARNESSES {
        let text = format!("{{\"GROUP\":{{\"PreToolUse\":[{OTHER_HOOK}]}}}}");
        let home = Home::with_settings(harness, &harness.template(&text));
        home.run(&["install"]);
        let mut settings = home.json(harness);
        let entries = settings[harness.group()]["PreToolUse"].as_array_mut();
        entries.unwrap().push(other.clone());
        home.put(harness, &settings.to_string());
        let link = home.path("meatbox");
        symlink(BINARY, &link).unwrap();
        home.run_as(&link, &["install"], "");
        let linked = harness.entry_for(link.to_str().unwrap());
        assert_eq!(
            home.json(harness)[harness.group()]["PreToolUse"],
            json!([other, linked, other])
        );
        home.run(&["hook", "off"]);
        assert_eq!(
            home.json(harness)[harness.group()]["PreToolUse"],
            json!([other, other])
        );
    }
}

#[test]
fn turning_it_off_lasts_until_it_is_turned_on() {
    let home = Home::new();
    home.run(&["install"]);
    let off = home.run(&["hook", "off"]);
    assert_eq!(home.run(&["hook", "off"])["claude"]["status"], "disabled");
    for harness in HARNESSES {
        assert_eq!(off[harness.key()]["status"], "disabled");
        assert_eq!(home.install(harness), "disabled");
    }
    home.run(&["uninstall"]);
    let output = home.run(&["install"]);
    for harness in HARNESSES {
        assert_eq!(report(&output, harness)["status"], "disabled");
        assert!(!home.settings(harness).exists());
    }
    assert_eq!(home.run(&["hook", "status"])["disabled"], true);
    assert_eq!(home.enabled(), [false, false]);
    let on = home.run(&["hook", "on"]);
    for harness in HARNESSES {
        assert_eq!(on[harness.key()]["status"], "enabled");
    }
    assert_eq!(home.enabled(), [true, true]);
}

#[test]
fn removing_the_entry_by_hand_also_lasts() {
    for harness in HARNESSES {
        let home = Home::with_settings(harness, "{}");
        home.run(&["install"]);
        home.put(harness, "{}");
        assert_eq!(home.enabled(), HARNESSES.map(|other| other != harness));
        assert_eq!(home.install(harness), "skipped_removed");
        assert_eq!(home.text(harness), "{}");
        let on = home.run(&["hook", "on"]);
        assert_eq!(on[harness.key()]["status"], "enabled");
    }
}

#[test]
fn settings_meatbox_cannot_own_are_left_alone() {
    for harness in HARNESSES {
        for text in [
            "{\"GROUP\":",
            "[]",
            "{\"GROUP\":[]}",
            "{\"GROUP\":{\"PreToolUse\":{}}}",
        ] {
            let text = harness.template(text);
            let home = Home::with_settings(harness, &text);
            assert_eq!(home.install(harness), "skipped_malformed", "{text}");
            home.run(&["uninstall"]);
            assert_eq!(home.text(harness), text);
        }
        let home = Home::new();
        fs::create_dir_all(home.settings(harness)).unwrap();
        assert_eq!(home.install(harness), "skipped_unreadable");
        let home = Home::with_settings(harness, "{}");
        home.run(&["install"]);
        let edited = home
            .text(harness)
            .replace("\"timeout\":10", "\"timeout\":20");
        home.put(harness, &edited);
        assert_eq!(home.install(harness), "skipped_modified");
        assert_eq!(home.text(harness), edited);
        let output = home.run(&["uninstall"]);
        assert!(report(&output, harness)["entryRemains"].is_null());
        assert_eq!(home.text(harness), "{}");
    }
}

#[test]
fn an_entry_that_cannot_be_removed_is_reported_and_stops_checking() {
    for harness in HARNESSES {
        let question = harness.question().to_string();
        for command in [&["hook", "off"][..], &["uninstall"]] {
            let home = Home::with_account();
            assert_eq!(home.check(harness, &question), harness.deny());
            let mut settings = home.json(harness);
            settings[harness.group()]["PreToolUse"][0]["hooks"]
                .as_array_mut()
                .unwrap()
                .push(json!({"type": "command", "command": "say done"}));
            let shared = settings.to_string();
            home.put(harness, &shared);
            let output = home.run(command);
            assert_eq!(
                report(&output, harness)["entryRemains"],
                true,
                "{command:?}"
            );
            assert_eq!(home.text(harness), shared);
            assert_eq!(home.check(harness, &question), harness.allow());
        }
    }
}

#[test]
fn a_linked_settings_file_stays_linked() {
    for harness in HARNESSES {
        let home = Home::new();
        home.write("dotfiles.json", "{}");
        fs::create_dir_all(home.settings(harness).parent().unwrap()).unwrap();
        symlink(home.path("dotfiles.json"), home.settings(harness)).unwrap();
        home.run(&["install"]);
        assert!(home.read("dotfiles.json").contains("hook check"));
        home.run(&["uninstall"]);
        assert!(home.settings(harness).is_symlink());
        assert_eq!(home.read("dotfiles.json"), "{}");
    }
}

#[test]
fn state_holds_no_copy_of_the_settings() {
    let secret = "{\"env\":{\"TOKEN\":\"synthetic-secret\"}}";
    let home = Home::with_settings(Claude, secret);
    home.put(Antigravity, secret);
    home.run(&["install"]);
    let state = ".local/share/meatbox/hook.json";
    assert!(!home.read(state).contains("synthetic-secret"));
    let mode = fs::metadata(home.path(state)).unwrap().permissions().mode();
    assert_eq!(mode & 0o777, 0o600);
}

#[test]
fn the_rule_file_belongs_to_the_user_once_they_change_it() {
    let rule = ".claude/rules/meatbox.md";
    let status = |home: &Home, command: &str| {
        let output = home.run(&[command]);
        output["rule"]["status"].as_str().unwrap().to_owned()
    };

    let home = Home::new();
    assert_eq!(status(&home, "install"), "installed");
    home.write(".claude/rules/mine.md", "Mine.");
    assert_eq!(status(&home, "uninstall"), "removed");
    assert!(!home.path(rule).exists());
    assert_eq!(home.read(".claude/rules/mine.md"), "Mine.");
    assert_eq!(status(&home, "install"), "installed");

    fs::remove_file(home.path(rule)).unwrap();
    for _ in 0..2 {
        assert_eq!(status(&home, "install"), "skipped_removed");
        assert!(!home.path(rule).exists());
    }
    assert_eq!(status(&home, "uninstall"), "removed");
    assert_eq!(status(&home, "install"), "installed");

    home.write(rule, "Edited.");
    assert_eq!(status(&home, "install"), "preserved");
    assert_eq!(status(&home, "uninstall"), "preserved");
    assert_eq!(home.read(rule), "Edited.");

    let mut home = Home::new();
    let work = home.path(".claude-work");
    home.env = vec![("CLAUDE_CONFIG_DIR", work.to_str().unwrap().into())];
    home.run(&["install"]);
    home.env.clear();
    home.run(&["install"]);
    assert_eq!(status(&home, "uninstall"), "removed");
    for name in [".claude-work/rules/meatbox.md", rule] {
        assert!(!home.path(name).exists(), "{name}");
    }

    let home = Home::new();
    home.write(rule, "Foreign.");
    home.write(".local/share/meatbox/skills/meatbox/SKILL.md", "Mine.");
    assert_eq!(status(&home, "install"), "preserved");
    assert_eq!(status(&home, "uninstall"), "not_installed");
    assert_eq!(home.read(rule), "Foreign.");

    fs::remove_file(home.path(rule)).unwrap();
    let output = home.run(&["install"]);
    assert!(output["preserved"].is_string());
    assert_eq!(output["rule"]["status"], "installed");
    assert_eq!(status(&home, "install"), "already_installed");
    assert_eq!(status(&home, "uninstall"), "removed");
    assert!(!home.path(".local/share/meatbox/installation.json").exists());
    assert_eq!(
        home.read(".local/share/meatbox/skills/meatbox/SKILL.md"),
        "Mine."
    );
}
