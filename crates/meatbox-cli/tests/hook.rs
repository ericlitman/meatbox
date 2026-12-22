use std::process::Command;

fn command_with_home(home: &std::path::Path, args: &[&str]) -> std::process::Output {
    Command::new(env!("CARGO_BIN_EXE_meatbox"))
        .args(args)
        .env("HOME", home)
        .env("PATH", "/usr/bin:/bin")
        .output()
        .expect("meatbox binary")
}

#[test]
fn hook_help_exposes_controls() {
    let output = Command::new(env!("CARGO_BIN_EXE_meatbox"))
        .args(["hook", "--help"])
        .output()
        .expect("meatbox binary");
    assert!(output.status.success());
    let text = String::from_utf8(output.stdout).expect("utf8 help");
    assert!(text.contains("off"));
    assert!(text.contains("on"));
    assert!(text.contains("status"));
}

#[test]
fn install_writes_claude_matcher_group_and_off_restores_settings() {
    let home = tempfile::tempdir().expect("home");
    let claude = home.path().join(".claude");
    std::fs::create_dir_all(&claude).expect("claude dir");
    std::fs::write(home.path().join(".claude.json"), b"{}").expect("claude marker");
    let settings = claude.join("settings.json");
    let original = b"{\n  \"hooks\": {\"PreToolUse\": []}\n}\n";
    std::fs::write(&settings, original).expect("settings");
    let installed = command_with_home(home.path(), &["install"]);
    assert!(installed.status.success());
    let value: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&settings).unwrap()).unwrap();
    let stop = value["hooks"]["Stop"].as_array().unwrap();
    assert_eq!(stop.len(), 1);
    assert!(stop[0]["hooks"].is_array());
    assert_eq!(stop[0]["hooks"][0]["type"], "command");
    let off = command_with_home(home.path(), &["hook", "off"]);
    assert!(off.status.success());
    assert_eq!(std::fs::read(&settings).unwrap(), original);
}

#[test]
fn check_reads_claude_snake_case_payload_and_fails_open_on_unreachable_server() {
    let home = tempfile::tempdir().expect("home");
    let input = serde_json::json!({
        "hook_event_name": "Stop",
        "stop_hook_active": false,
        "last_assistant_message": "Should I proceed?"
    });
    let mut child = Command::new(env!("CARGO_BIN_EXE_meatbox"))
        .args(["hook", "check", "--claude"])
        .env("HOME", home.path())
        .env("PATH", "/usr/bin:/bin")
        .env("MEATBOX_URL", "http://127.0.0.1:9")
        .env("MEATBOX_TOKEN", "synthetic")
        .env_remove("T3CODE_THREAD_ID")
        .env_remove("CLAUDE_CODE_ENTRYPOINT")
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .expect("meatbox binary");
    use std::io::Write;
    child
        .stdin
        .take()
        .unwrap()
        .write_all(input.to_string().as_bytes())
        .unwrap();
    let output = child.wait_with_output().expect("check output");
    assert!(output.status.success());
    assert_eq!(output.stdout, b"null\n");
    let log = std::fs::read_to_string(home.path().join(".local/share/meatbox/hook.log")).unwrap();
    assert!(log.contains("server_unreachable"));
}
