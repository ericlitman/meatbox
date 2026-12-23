use serde_json::{json, Value};
use std::{
    fs,
    io::{Read, Write},
    net::TcpListener,
    os::unix::fs::{symlink, PermissionsExt},
    path::PathBuf,
    process::{Command, Stdio},
    thread,
    time::Duration,
};
use time::{format_description::well_known::Rfc3339, OffsetDateTime};

const QUESTION: &str = "Both layouts work.\n\nShould I ship the second one?";
const THREAD: &str = "t3-thread://v2/env-demo/thread-demo";
const OTHER_HOOK: &str = r#"{"hooks":[{"type":"command","command":"say done"}]}"#;

struct Home {
    dir: tempfile::TempDir,
    env: Vec<(&'static str, String)>,
}

impl Home {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        fs::create_dir(dir.path().join(".claude")).unwrap();
        fs::write(dir.path().join(".claude.json"), "{}").unwrap();
        let home = Self { dir, env: vec![] };
        home.transcript(&[human("2026-01-01T10:00:00Z")]);
        home
    }

    fn with_settings(text: &str) -> Self {
        let home = Self::new();
        fs::write(home.settings(), text).unwrap();
        home
    }

    fn with_server(response: Response) -> Self {
        let mut home = Self::new();
        home.env.push(("MEATBOX_URL", serve(response)));
        home.env.push(("MEATBOX_TOKEN", "synthetic".into()));
        home.install();
        home
    }

    fn settings(&self) -> PathBuf {
        self.dir.path().join(".claude/settings.json")
    }

    fn text(&self) -> String {
        fs::read_to_string(self.settings()).unwrap()
    }

    fn log(&self) -> String {
        fs::read_to_string(self.dir.path().join(".local/share/meatbox/hook.log"))
            .unwrap_or_default()
    }

    fn run_as(&self, binary: &str, args: &[&str], stdin: &str) -> Value {
        let mut child = Command::new(binary)
            .args(args)
            .env_clear()
            .env("HOME", self.dir.path())
            .env("PATH", "/usr/bin:/bin")
            .envs(self.env.iter().map(|(name, value)| (name, value)))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(stdin.as_bytes())
            .unwrap();
        let output = child.wait_with_output().unwrap();
        assert!(output.status.success(), "{args:?}");
        serde_json::from_slice(&output.stdout).unwrap_or(Value::Null)
    }

    fn run(&self, args: &[&str]) -> Value {
        self.run_as(env!("CARGO_BIN_EXE_meatbox"), args, "")
    }

    fn install(&self) -> String {
        self.run(&["install"])["claudeHook"]["status"]
            .as_str()
            .unwrap()
            .to_owned()
    }

    fn stop(&self, reply: &str, extra: Value) -> Value {
        let mut input = json!({
            "session_id": "session-demo",
            "transcript_path": self.dir.path().join("transcript.jsonl"),
            "cwd": self.dir.path(),
            "permission_mode": "default",
            "hook_event_name": "Stop",
            "stop_hook_active": false,
            "last_assistant_message": reply,
            "background_tasks": [],
            "session_crons": []
        });
        input
            .as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        self.run_as(
            env!("CARGO_BIN_EXE_meatbox"),
            &["hook", "check", "--claude"],
            &input.to_string(),
        )
    }

    fn holds(&self, reply: &str) -> bool {
        self.stop(reply, json!({}))["decision"] == "block"
    }

    fn transcript(&self, lines: &[Value]) {
        let text: Vec<String> = lines.iter().map(Value::to_string).collect();
        fs::write(self.dir.path().join("transcript.jsonl"), text.join("\n")).unwrap();
    }
}

enum Response {
    Requests(Value),
    Failure,
    Slow,
}

fn serve(response: Response) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { return };
            let _ = stream.read(&mut [0; 4096]);
            let (status, body) = match &response {
                Response::Requests(rows) => ("200 OK", json!({"requests": rows})),
                Response::Failure => ("500 Internal Server Error", json!({"error": "synthetic"})),
                Response::Slow => {
                    thread::sleep(Duration::from_secs(4));
                    ("200 OK", json!({"requests": []}))
                }
            };
            let body = body.to_string();
            let _ = write!(
                stream,
                "HTTP/1.1 {status}\r\ncontent-type: application/json\r\nx-meatbox-account-id: acct_synthetic\r\nconnection: close\r\ncontent-length: {}\r\n\r\n{body}",
                body.len()
            );
        }
    });
    url
}

fn request(id: &str, kind: &str, received_at: &str) -> Value {
    json!({
        "requestId": id, "interactionKind": kind, "state": "open",
        "threadUrl": THREAD, "receivedAt": received_at
    })
}

fn human(at: &str) -> Value {
    json!({"type":"user","timestamp":at,"message":{"role":"user","content":"Please look."}})
}

fn tool(id: &str, name: &str, input: Value) -> Value {
    json!({"type":"assistant","message":{"role":"assistant","content":[
        {"type":"tool_use","id":id,"name":name,"input":input}]}})
}

fn result(id: &str, content: &str, is_error: bool) -> Value {
    json!({"type":"user","message":{"role":"user","content":[
        {"type":"tool_result","tool_use_id":id,"content":content,"is_error":is_error}]}})
}

fn ask(kind: &str) -> Value {
    json!({"manifest":{"interaction":{"kind":kind}}})
}

#[test]
fn install_writes_the_entry_claude_code_reads() {
    let home = Home::new();
    assert_eq!(home.install(), "enabled");
    let settings: Value = serde_json::from_str(&home.text()).unwrap();
    let group = &settings["hooks"]["Stop"][0];
    assert_eq!(group["hooks"][0]["type"], "command");
    assert!(group["hooks"][0]["command"]
        .as_str()
        .unwrap()
        .ends_with("' hook check --claude || true"));
    assert!(home.run(&["install"])["claudeHook"]["disableCommand"] == "meatbox hook off");
}

#[test]
fn off_and_uninstall_restore_the_settings_exactly() {
    let settings = [
        "{}".to_owned(),
        "{\n  \"model\": \"opus\"\n}\n".into(),
        "{\r\n\t\"hooks\": {}\r\n}\r\n".into(),
        "{\"hooks\":{\"Stop\":[]}}".into(),
        "{\"hooks\":{\"PreToolUse\":[]},\"env\":{\"A\":\"}\"}}".into(),
        format!("{{\n  \"hooks\": {{\n    \"Stop\": [\n      {OTHER_HOOK}\n    ]\n  }}\n}}\n"),
    ];
    for text in &settings {
        for command in [&["hook", "off"][..], &["uninstall"]] {
            let home = Home::with_settings(text);
            fs::set_permissions(home.settings(), fs::Permissions::from_mode(0o640)).unwrap();
            assert_eq!(home.install(), "enabled");
            assert_eq!(home.install(), "already_enabled");
            home.run(command);
            assert_eq!(&home.text(), text);
            let mode = fs::metadata(home.settings()).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o640);
        }
    }
}

#[test]
fn a_settings_file_that_meatbox_created_is_removed() {
    let home = Home::new();
    home.install();
    home.install();
    home.run(&["hook", "off"]);
    assert!(!home.settings().exists());
}

#[test]
fn off_keeps_later_edits_and_leaves_no_empty_containers() {
    let home = Home::with_settings("{\"model\":\"opus\"}");
    home.install();
    let mut settings: Value = serde_json::from_str(&home.text()).unwrap();
    settings["env"] = json!({"A": "1"});
    fs::write(home.settings(), settings.to_string()).unwrap();
    home.run(&["hook", "off"]);
    let left: Value = serde_json::from_str(&home.text()).unwrap();
    assert_eq!(left, json!({"model": "opus", "env": {"A": "1"}}));
}

#[test]
fn other_stop_hooks_survive_before_and_after_ours() {
    let home = Home::with_settings(&format!("{{\"hooks\":{{\"Stop\":[{OTHER_HOOK}]}}}}"));
    home.install();
    let mut settings: Value = serde_json::from_str(&home.text()).unwrap();
    let other: Value = serde_json::from_str(OTHER_HOOK).unwrap();
    let stop = settings["hooks"]["Stop"].as_array_mut().unwrap();
    stop.push(other.clone());
    fs::write(home.settings(), settings.to_string()).unwrap();
    assert_eq!(home.install(), "already_enabled");
    home.run(&["hook", "off"]);
    let left: Value = serde_json::from_str(&home.text()).unwrap();
    assert_eq!(left["hooks"]["Stop"], json!([other, other]));
}

#[test]
fn an_upgrade_replaces_only_our_entry_and_keeps_the_link_it_was_run_through() {
    let home = Home::with_settings(&format!("{{\"hooks\":{{\"Stop\":[{OTHER_HOOK}]}}}}"));
    home.install();
    let link = home.dir.path().join("meatbox");
    symlink(env!("CARGO_BIN_EXE_meatbox"), &link).unwrap();
    home.run_as(link.to_str().unwrap(), &["install"], "");
    let settings: Value = serde_json::from_str(&home.text()).unwrap();
    let stop = settings["hooks"]["Stop"].as_array().unwrap();
    assert_eq!(stop.len(), 2);
    assert_eq!(
        stop[1]["hooks"][0]["command"],
        format!("'{}' hook check --claude || true", link.display())
    );
}

#[test]
fn turning_it_off_lasts_until_it_is_turned_on() {
    let home = Home::with_settings("{}");
    home.install();
    home.run(&["hook", "off"]);
    assert_eq!(home.install(), "disabled");
    home.run(&["uninstall"]);
    assert_eq!(home.install(), "disabled");
    assert_eq!(home.text(), "{}");
    assert_eq!(home.run(&["hook", "on"])["status"], "enabled");
}

#[test]
fn removing_the_entry_by_hand_also_lasts() {
    let home = Home::with_settings("{}");
    home.install();
    fs::write(home.settings(), "{}").unwrap();
    assert_eq!(home.install(), "skipped_removed");
    assert_eq!(home.text(), "{}");
    assert_eq!(home.run(&["hook", "on"])["status"], "enabled");
}

#[test]
fn settings_meatbox_cannot_own_are_left_alone() {
    for (text, status) in [
        ("{\"hooks\":", "skipped_malformed"),
        ("[]", "skipped_malformed"),
        ("{\"hooks\":[]}", "skipped_malformed"),
        ("{\"hooks\":{\"Stop\":{}}}", "skipped_malformed"),
    ] {
        let home = Home::with_settings(text);
        assert_eq!(home.install(), status, "{text}");
        assert_eq!(home.text(), text);
    }
    let home = Home::new();
    fs::create_dir(home.settings()).unwrap();
    assert_eq!(home.install(), "skipped_unreadable");
    let home = Home::with_settings("{}");
    home.install();
    let edited = home.text().replace("\"timeout\":10", "\"timeout\":20");
    fs::write(home.settings(), &edited).unwrap();
    assert_eq!(home.install(), "skipped_modified");
    assert_eq!(home.text(), edited);
}

#[test]
fn claude_code_can_be_installed_later() {
    let home = Home::new();
    fs::remove_file(home.dir.path().join(".claude.json")).unwrap();
    assert_eq!(home.install(), "skipped_not_installed");
    assert_eq!(home.install(), "skipped_not_installed");
    assert!(!home.settings().exists());
    fs::write(home.dir.path().join(".claude.json"), "{}").unwrap();
    assert_eq!(home.install(), "enabled");
}

#[test]
fn state_holds_no_copy_of_the_settings() {
    let home = Home::with_settings("{\"env\":{\"TOKEN\":\"synthetic-secret\"}}");
    home.install();
    let path = home.dir.path().join(".local/share/meatbox/hook.json");
    assert!(!fs::read_to_string(&path)
        .unwrap()
        .contains("synthetic-secret"));
    assert_eq!(
        fs::metadata(path).unwrap().permissions().mode() & 0o777,
        0o600
    );
}

#[test]
fn an_unfiled_question_is_held_once_and_logged_without_its_text() {
    let home = Home::with_server(Response::Requests(json!([])));
    let first = home.stop(QUESTION, json!({}));
    assert_eq!(first["decision"], "block");
    assert!(first["systemMessage"]
        .as_str()
        .unwrap()
        .contains("meatbox hook off"));
    let second = home.stop(QUESTION, json!({}));
    assert_eq!(second["decision"], "block");
    assert!(second["systemMessage"].is_null());
    assert!(!home.holds("The second layout is in place and all tests pass."));
    assert_eq!(home.log().matches("\"hold\"").count(), 2);
    assert!(!home.log().contains("layout"));
}

#[test]
fn exempt_turns_end() {
    for extra in [
        json!({"stop_hook_active": true}),
        json!({"agent_id": "agent-demo"}),
        json!({"hook_event_name": "SubagentStop"}),
        json!({"last_assistant_message": null}),
    ] {
        let home = Home::with_server(Response::Requests(json!([])));
        assert!(home.stop(QUESTION, extra.clone()).is_null(), "{extra}");
    }
    for (name, value) in [
        ("CLAUDE_CODE_ENTRYPOINT", "sdk-cli"),
        ("MEATBOX_HOOK_DISABLED", "1"),
        ("T3CODE_THREAD_ID", "thread:delegated-task:demo"),
        ("T3CODE_THREAD_ID", "workflow:demo"),
    ] {
        let mut home = Home::with_server(Response::Requests(json!([])));
        home.env.push((name, value.into()));
        assert!(!home.holds(QUESTION), "{name}");
        assert!(home.log().is_empty(), "{name}");
    }
    let home = Home::with_server(Response::Requests(json!([])));
    home.run(&["hook", "off"]);
    assert!(!home.holds(QUESTION));
}

#[test]
fn every_failure_lets_the_turn_end() {
    let home = Home::new();
    home.install();
    assert!(!home.holds(QUESTION));
    assert!(home.log().contains("no_account"));
    for (response, reason) in [
        (Response::Failure, "server_unavailable"),
        (Response::Slow, "timeout"),
    ] {
        let home = Home::with_server(response);
        assert!(!home.holds(QUESTION), "{reason}");
        assert!(home.log().contains(reason), "{reason}: {}", home.log());
    }
    let home = Home::with_server(Response::Requests(json!([])));
    fs::remove_file(home.dir.path().join("transcript.jsonl")).unwrap();
    assert!(!home.holds(QUESTION));
    assert!(home.log().contains("prompt_not_found"));
    let mut home = Home::new();
    home.env.push(("MEATBOX_URL", "http://127.0.0.1:9".into()));
    home.env.push(("MEATBOX_TOKEN", "synthetic".into()));
    home.install();
    assert!(!home.holds(QUESTION));
    assert!(home.log().contains("server_unavailable"));
    let garbled = home.run_as(
        env!("CARGO_BIN_EXE_meatbox"),
        &["hook", "check", "--claude"],
        "{",
    );
    assert!(garbled.is_null());
}

#[test]
fn a_reference_counts_unless_it_is_an_artifact() {
    let rows = json!([
        request("req_AAAABBBBCCCCDDDD", "choice", "2026-01-01T00:00:00Z"),
        request("req_EEEEFFFFGGGGHHHH", "artifact", "2026-01-01T00:00:00Z"),
    ]);
    let home = Home::with_server(Response::Requests(rows));
    assert!(!home.holds(&format!("{QUESTION} (`req_AAAABBBBCCCCDDDD`)")));
    assert!(!home.holds(&format!("{QUESTION} (`req_UNLISTEDUNLISTED`)")));
    assert!(home.holds(&format!("{QUESTION} (`req_EEEEFFFFGGGGHHHH`)")));
    assert!(home.holds(QUESTION));
}

#[test]
fn only_a_request_from_this_thread_and_turn_counts() {
    let prompted = OffsetDateTime::now_utc() - Duration::from_secs(100);
    let at = |seconds| {
        (prompted + time::Duration::seconds(seconds))
            .format(&Rfc3339)
            .unwrap()
    };
    let prompt = human(&at(0));
    let blob = json!({"type":"api-request-blob","message":prompt["message"]});
    for (thread, received, kind, lines, held) in [
        ("thread-demo", 5, "choice", vec![&prompt], false),
        ("thread-demo", 5, "artifact", vec![&prompt], true),
        ("thread-demo", -100, "choice", vec![&prompt], true),
        ("thread-demo", -100, "choice", vec![&prompt, &blob], true),
        ("thread-other", 5, "choice", vec![&prompt], true),
    ] {
        let rows = json!([request("req_AAAABBBBCCCCDDDD", kind, &at(received))]);
        let mut home = Home::with_server(Response::Requests(rows));
        home.env.push(("T3CODE_ENVIRONMENT_ID", "env-demo".into()));
        home.env.push(("T3CODE_THREAD_ID", thread.into()));
        home.transcript(&lines.iter().copied().cloned().collect::<Vec<_>>());
        assert_eq!(
            home.holds(QUESTION),
            held,
            "{thread} {received} {kind} {lines:?}"
        );
    }
}

#[test]
fn a_request_filed_in_this_turn_counts_outside_t3() {
    let now = "2026-01-01T10:00:00Z";
    let mcp = "mcp__meatbox__ask";
    let filed = "{\"requestId\":\"req_AAAABBBBCCCCDDDD\"}";
    let command = json!({"command": "\"$HOME/bin/meatbox\" --account a \\\n  ask --question Demo | jq -r .openUrl"});
    let link = "https://meatbox.app/request#account=acct_1&id=req_AAAABBBBCCCCDDDD";
    for (lines, held) in [
        (
            vec![
                human(now),
                tool("a", mcp, ask("choice")),
                result("a", filed, false),
            ],
            false,
        ),
        (
            vec![
                human(now),
                tool("a", "Bash", command),
                result("a", link, false),
            ],
            false,
        ),
        (
            vec![
                human(now),
                tool("a", mcp, ask("artifact")),
                result("a", filed, false),
            ],
            true,
        ),
        (
            vec![
                human(now),
                tool("a", mcp, ask("choice")),
                result("a", filed, true),
            ],
            true,
        ),
        (
            vec![
                human(now),
                tool("a", mcp, ask("choice")),
                result("a", filed, false),
                human(now),
            ],
            true,
        ),
        (vec![human(now)], true),
    ] {
        let home = Home::with_server(Response::Requests(json!([])));
        home.transcript(&lines);
        assert_eq!(home.holds(QUESTION), held, "{lines:?}");
    }
}

#[test]
fn a_binary_that_is_older_or_gone_never_blocks_a_turn() {
    let home = Home::new();
    home.install();
    let settings: Value = serde_json::from_str(&home.text()).unwrap();
    let command = settings["hooks"]["Stop"][0]["hooks"][0]["command"]
        .as_str()
        .unwrap()
        .to_owned();
    let binary = env!("CARGO_BIN_EXE_meatbox");
    for replacement in ["/usr/bin/false", "/nonexistent/meatbox"] {
        let status = Command::new("/bin/sh")
            .args(["-c", &command.replace(binary, replacement)])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .unwrap();
        assert!(status.success(), "{replacement}");
    }
}

#[test]
fn a_linked_settings_file_stays_linked() {
    let home = Home::new();
    let real = home.dir.path().join("dotfiles.json");
    fs::write(&real, "{}").unwrap();
    symlink(&real, home.settings()).unwrap();
    home.install();
    assert!(fs::read_to_string(&real).unwrap().contains("hook check"));
    home.run(&["uninstall"]);
    assert!(home.settings().is_symlink());
    assert_eq!(fs::read_to_string(&real).unwrap(), "{}");
}

#[test]
fn an_entry_that_cannot_be_removed_is_reported_and_stops_checking() {
    for command in [&["hook", "off"][..], &["uninstall"]] {
        let home = Home::with_server(Response::Requests(json!([])));
        assert!(home.holds(QUESTION));
        let mut settings: Value = serde_json::from_str(&home.text()).unwrap();
        settings["hooks"]["Stop"][0]["hooks"]
            .as_array_mut()
            .unwrap()
            .push(json!({"type": "command", "command": "say done"}));
        let shared = settings.to_string();
        fs::write(home.settings(), &shared).unwrap();
        let output = home.run(command);
        let report = output.get("claudeHook").unwrap_or(&output);
        assert_eq!(report["entryRemains"], true, "{command:?}");
        assert_eq!(home.text(), shared);
        assert!(!home.holds(QUESTION));
    }
    let home = Home::with_settings("{}");
    home.install();
    let edited = home.text().replace("\"timeout\":10", "\"timeout\":5");
    fs::write(home.settings(), edited).unwrap();
    let output = home.run(&["uninstall"]);
    assert!(output["claudeHook"]["entryRemains"].is_null());
    assert_eq!(home.text(), "{}");
}

#[test]
fn status_reports_what_is_in_the_settings() {
    let home = Home::with_settings("{}");
    assert_eq!(home.run(&["hook", "status"])["enabled"], false);
    home.install();
    assert_eq!(home.run(&["hook", "status"])["enabled"], true);
    fs::write(home.settings(), "{}").unwrap();
    assert_eq!(home.run(&["hook", "status"])["enabled"], false);
}

#[test]
fn a_repeated_key_is_edited_where_claude_code_reads_it() {
    let text = "{\"hooks\":{\"Stop\":[]},\"hooks\":{\"Stop\":[]}}";
    let home = Home::with_settings(text);
    home.install();
    let settings: Value = serde_json::from_str(&home.text()).unwrap();
    assert_eq!(settings["hooks"]["Stop"].as_array().unwrap().len(), 1);
    home.run(&["hook", "off"]);
    assert_eq!(home.text(), text);
}
