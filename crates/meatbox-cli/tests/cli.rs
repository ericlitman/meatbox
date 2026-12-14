use serde_json::Value;
use std::{
    io::{BufRead, BufReader, Write},
    net::{TcpListener, TcpStream},
    path::Path,
    process::{Child, Command, Stdio},
    time::{Duration, Instant},
};

#[test]
fn commands() {
    for (args, expected) in [
        (
            &["--version"][..],
            concat!("meatbox ", env!("CARGO_PKG_VERSION")),
        ),
        (&["--help"], "Usage: meatbox"),
        (&["serve", "--check"], "http://127.0.0.1:7420"),
        (
            &["serve", "--check", "--bind", "[::1]:8080"],
            "http://[::1]:8080",
        ),
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_meatbox"))
            .args(args)
            .output()
            .unwrap();
        assert!(output.status.success(), "{args:?}");
        assert!(String::from_utf8(output.stdout).unwrap().contains(expected));
        assert!(output.stderr.is_empty());
    }
}

#[test]
fn invalid_bind() {
    let output = Command::new(env!("CARGO_BIN_EXE_meatbox"))
        .args(["serve", "--check", "--bind", "invalid"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
    assert!(String::from_utf8(output.stderr)
        .unwrap()
        .contains("Invalid --bind"));
}

struct Server(Child);

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn meatbox(state: &Path, env: &[(&str, &str)], args: &[&str]) -> Value {
    let output = Command::new(env!("CARGO_BIN_EXE_meatbox"))
        .arg("--state-dir")
        .arg(state)
        .env_remove("MEATBOX_URL")
        .env_remove("MEATBOX_TOKEN")
        .envs(env.iter().copied())
        .args(args)
        .output()
        .unwrap();
    let text = if output.status.success() {
        output.stdout
    } else {
        output.stderr
    };
    serde_json::from_slice(&text).unwrap()
}

#[test]
fn pairing_migration_and_shutdown() {
    let dir = tempfile::tempdir().unwrap();
    let port = TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port();
    let bind = format!("127.0.0.1:{port}");
    let url = format!("http://{bind}");
    let data = dir.path().join("server");
    let mut server = Server(
        Command::new(env!("CARGO_BIN_EXE_meatbox"))
            .args([
                "serve",
                "--bootstrap-owner",
                "--json-startup",
                "--bind",
                &bind,
            ])
            .arg("--data-dir")
            .arg(&data)
            .stdout(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let mut startup = String::new();
    BufReader::new(server.0.stdout.take().unwrap())
        .read_line(&mut startup)
        .unwrap();
    let startup: Value = serde_json::from_str(&startup).unwrap();
    let owner = [
        ("MEATBOX_URL", url.as_str()),
        ("MEATBOX_TOKEN", startup["ownerToken"].as_str().unwrap()),
    ];
    let state = dir.path().join("client");

    let created = meatbox(&state, &owner, &["project", "create", "alpha"]);
    assert_eq!(created["slug"], "alpha");
    let mut env = owner.to_vec();
    env.push(("PATH", ""));
    let bound = Command::new(env!("CARGO_BIN_EXE_meatbox"))
        .args(["project", "bind", "-p", "alpha", "--here"])
        .env_clear()
        .envs(env)
        .current_dir(dir.path())
        .output()
        .unwrap();
    assert!(bound.status.success(), "{bound:?}");

    let offer = (0..64)
        .map(|_| meatbox(&state, &owner, &["pair", "create"]))
        .find(|offer| offer["token"].as_str().unwrap().contains('-'))
        .unwrap();
    let token = offer["token"].as_str().unwrap();
    let join = ["join", token];
    let blocked = dir.path().join("blocked");
    std::fs::write(&blocked, "").unwrap();
    let pairing = [("MEATBOX_URL", url.as_str())];
    assert!(meatbox(&blocked.join("state"), &pairing, &join)["error"].is_string());
    assert_eq!(meatbox(&state, &pairing, &join)["publicUrl"], url.as_str());

    let migrate = ["endpoint-migrate", "https://new.example"];
    assert_eq!(meatbox(&state, &owner, &migrate)["seq"], 1);
    let missing = meatbox(&state, &[], &["token", "revoke", "cred_missing"]);
    assert_eq!(missing["status"], 404);
    let active = std::fs::read_to_string(state.join("active")).unwrap();
    let profile = state.join("accounts").join(active).join("profile.json");
    let saved = || serde_json::from_slice::<Value>(&std::fs::read(&profile).unwrap()).unwrap();
    let owned = saved();
    assert_eq!(owned["publicUrl"], "https://new.example");

    let publisher = meatbox(&state, &owner, &["pair", "create", "--kind", "publisher"]);
    let publisher = publisher["token"].as_str().unwrap();
    let refused = meatbox(&state, &pairing, &["join", publisher]);
    assert!(refused["error"]
        .as_str()
        .unwrap()
        .contains("owner credential"));
    let unused = meatbox(&state, &pairing, &["pair", "inspect", publisher]);
    assert_eq!(unused["credentialKind"], "publisher");
    assert_eq!(saved()["token"], owned["token"]);

    let again = meatbox(&state, &owner, &["pair", "create"]);
    meatbox(
        &state,
        &pairing,
        &["join", again["token"].as_str().unwrap()],
    );
    let rejoined = saved();
    assert_ne!(rejoined["token"], owned["token"]);
    assert_eq!(rejoined["publicUrl"], "https://new.example");
    assert_eq!(rejoined["lastMigrationSeq"], 1);

    let mut stalled = TcpStream::connect(&bind).unwrap();
    stalled
        .write_all(b"POST /v1/pair/inspect HTTP/1.1\r\nHost: x\r\nContent-Length: 9\r\n")
        .unwrap();
    stalled
        .write_all(b"Content-Type: application/json\r\n\r\n{")
        .unwrap();
    let pid = server.0.id().to_string();
    assert!(Command::new("kill")
        .args(["-TERM", &pid])
        .status()
        .unwrap()
        .success());
    let started = Instant::now();
    let status = loop {
        if let Some(status) = server.0.try_wait().unwrap() {
            break status;
        }
        assert!(started.elapsed() < Duration::from_secs(20));
        std::thread::sleep(Duration::from_millis(100));
    };
    assert!(status.success());
    assert_eq!(
        std::fs::metadata(data.join("meatbox.sqlite3-wal"))
            .unwrap()
            .len(),
        0
    );
}
