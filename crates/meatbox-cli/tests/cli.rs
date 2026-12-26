use serde_json::Value;
use std::{
    fs::Permissions,
    io::{BufRead, BufReader, Read, Write},
    net::{TcpListener, TcpStream},
    os::unix::fs::PermissionsExt,
    path::Path,
    process::{Child, Command, ExitStatus, Stdio},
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

impl Server {
    fn exit_status(&mut self) -> ExitStatus {
        let started = Instant::now();
        loop {
            if let Some(status) = self.0.try_wait().unwrap() {
                return status;
            }
            assert!(started.elapsed() < Duration::from_secs(20));
            std::thread::sleep(Duration::from_millis(100));
        }
    }

    fn expect_clean_exit(&mut self) {
        let status = self.exit_status();
        assert!(status.success(), "{status}");
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn serve_on_any_port(dir: &Path, stdin: impl Into<Stdio>, flags: &[&str]) -> (Server, String) {
    let mut server = Server(
        Command::new(env!("CARGO_BIN_EXE_meatbox"))
            .args([
                "serve",
                "--json-startup",
                "--bind",
                "127.0.0.1:0",
                "--data-dir",
            ])
            .arg(dir)
            .args(flags)
            .stdin(stdin)
            .stdout(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let mut startup = String::new();
    BufReader::new(server.0.stdout.take().unwrap())
        .read_line(&mut startup)
        .unwrap();
    let startup: Value = serde_json::from_str(&startup).unwrap();
    let url = startup["endpoint"].as_str().unwrap().to_string();
    assert!(!url.ends_with(":0"), "{url}");
    (server, url)
}

fn health(url: &str) -> u16 {
    ureq::get(format!("{url}/health"))
        .call()
        .unwrap()
        .status()
        .as_u16()
}

#[test]
fn stdin_eof_shutdown_is_opt_in() {
    let dir = tempfile::tempdir().unwrap();
    let flags = ["--exit-on-stdin-eof"];

    let (mut helper, url) = serve_on_any_port(dir.path(), Stdio::piped(), &flags);
    assert_eq!(health(&url), 200);
    drop(helper.0.stdin.take().unwrap());
    helper.expect_clean_exit();

    serve_on_any_port(dir.path(), Stdio::null(), &flags)
        .0
        .expect_clean_exit();

    let (reader, writer) = std::io::pipe().unwrap();
    rustix::io::ioctl_fionbio(&reader, true).unwrap();
    let (mut nonblocking, url) = serve_on_any_port(&dir.path().join("nonblocking"), reader, &flags);
    std::thread::sleep(Duration::from_millis(500));
    assert_eq!(health(&url), 200);
    assert!(nonblocking.0.try_wait().unwrap().is_none());
    drop(writer);
    nonblocking.expect_clean_exit();

    let (mut standalone, url) =
        serve_on_any_port(&dir.path().join("standalone"), Stdio::null(), &[]);
    assert_eq!(health(&url), 200);
    assert!(standalone.0.try_wait().unwrap().is_none());
}

#[test]
fn invalid_t3_grant_leaves_the_owner_bootstrap_unclaimed() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("server");
    let grant = dir.path().join("grant.json");
    let serve = |grant: &Path| {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_meatbox"));
        cmd.args([
            "serve",
            "--bootstrap-owner",
            "--t3-grant-stdin",
            "--json-startup",
            "--bind",
            "127.0.0.1:0",
            "--data-dir",
        ])
        .arg(&data)
        .stdin(std::fs::File::open(grant).unwrap())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
        cmd
    };
    std::fs::write(&grant, "not a grant").unwrap();
    let refused = serve(&grant).output().unwrap();
    assert!(!refused.status.success());
    assert!(refused.stdout.is_empty());
    assert!(!data.join("meatbox.sqlite3").exists());
    std::fs::write(
        &grant,
        r#"{"environmentId":"env","endpoint":"http://127.0.0.1:9/mcp","token":"synthetic",
        "expiresAt":4102444800,"grantGeneration":"aaaaaaaa-1111-2222-3333-000000000000"}"#,
    )
    .unwrap();
    let mut server = Server(serve(&grant).spawn().unwrap());
    let mut startup = String::new();
    BufReader::new(server.0.stdout.take().unwrap())
        .read_line(&mut startup)
        .unwrap();
    let startup: Value = serde_json::from_str(&startup).unwrap();
    assert!(startup["ownerToken"].is_string(), "{startup}");
}

#[test]
fn stdin_eof_shutdown_rejects_a_terminal() {
    use rustix::pty::{grantpt, openpt, ptsname, unlockpt, OpenptFlags};
    let controller = openpt(OpenptFlags::RDWR | OpenptFlags::NOCTTY).unwrap();
    grantpt(&controller).unwrap();
    unlockpt(&controller).unwrap();
    let terminal = ptsname(&controller, Vec::new()).unwrap();
    let terminal = || {
        std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(terminal.to_str().unwrap())
            .unwrap()
    };
    let dir = tempfile::tempdir().unwrap();
    let serve = |args: &[&str]| {
        Server(
            Command::new(env!("CARGO_BIN_EXE_meatbox"))
                .args(["serve", "--exit-on-stdin-eof", "--bind", "127.0.0.1:0"])
                .arg("--data-dir")
                .arg(dir.path())
                .args(args)
                .stdin(terminal())
                .stdout(Stdio::null())
                .stderr(Stdio::piped())
                .spawn()
                .unwrap(),
        )
    };

    let mut rejected = serve(&[]);
    assert_eq!(rejected.exit_status().code(), Some(2));
    let mut stderr = String::new();
    rejected
        .0
        .stderr
        .take()
        .unwrap()
        .read_to_string(&mut stderr)
        .unwrap();
    assert!(stderr.contains("requires piped stdin"), "{stderr}");
    serve(&["--check"]).expect_clean_exit();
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
    assert!(meatbox(&blocked.join("state"), &pairing, &join)["message"].is_string());
    assert_eq!(meatbox(&state, &pairing, &join)["publicUrl"], url.as_str());

    let migrate = ["endpoint-migrate", "https://new.example"];
    assert!(meatbox(&state, &owner, &migrate)["code"].is_string());
    let missing = meatbox(&state, &[], &["token", "revoke", "cred_missing"]);
    assert_eq!(missing["status"], 404);
    let active = std::fs::read_to_string(state.join("active")).unwrap();
    let profile = state.join("accounts").join(active).join("profile.json");
    let saved = || serde_json::from_slice::<Value>(&std::fs::read(&profile).unwrap()).unwrap();
    let owned = saved();
    assert_eq!(owned["publicUrl"], url.as_str());

    for grant in [["--kind", "publisher"], ["-p", "alpha"]] {
        let offer = meatbox(&state, &owner, &[&["pair", "create"][..], &grant].concat());
        let offer = offer["token"].as_str().unwrap();
        let refused = meatbox(&state, &pairing, &["join", "--", offer]);
        assert!(
            refused["message"]
                .as_str()
                .is_some_and(|error| error.contains("owner credential")),
            "{grant:?} {refused}"
        );
        let unused = meatbox(&state, &pairing, &["pair", "inspect", "--", offer]);
        assert_eq!(unused["manages"], false, "{grant:?}");
        assert_eq!(saved()["token"], owned["token"]);
    }

    let again = meatbox(&state, &owner, &["pair", "create"]);
    let again = again["token"].as_str().unwrap();
    meatbox(&state, &pairing, &["join", "--", again]);
    let rejoined = saved();
    assert_ne!(rejoined["token"], owned["token"]);
    assert_eq!(rejoined["publicUrl"], url.as_str());
    assert_eq!(rejoined["lastMigrationSeq"], 0);
    let account = profile.parent().unwrap();
    let mode = |mode| std::fs::set_permissions(account, Permissions::from_mode(mode)).unwrap();
    mode(0o500);
    let issued = meatbox(&state, &[], &["token", "create"]);
    mode(0o700);
    assert!(issued["token"].is_string(), "{issued}");
    assert_eq!(saved()["lastMigrationSeq"], 0);
    meatbox(&state, &[], &["token", "revoke", "cred_missing"]);
    let migrated = saved();
    assert_eq!(migrated["publicUrl"], url.as_str());
    assert_eq!(migrated["lastMigrationSeq"], 0);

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
    server.expect_clean_exit();
    assert_eq!(
        std::fs::metadata(data.join("meatbox.sqlite3-wal"))
            .unwrap()
            .len(),
        0
    );
}

#[test]
fn interrupted_local_install_and_scoped_publisher() {
    let dir = tempfile::tempdir().unwrap();
    let state = dir.path();
    let address = TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .to_string();
    let command = |args: &[&str]| {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_meatbox"));
        cmd.current_dir(state)
            .env_clear()
            .env("PATH", "/usr/bin:/bin")
            .arg("--state-dir")
            .arg(state)
            .args(args);
        cmd
    };
    let init = ["local", "initialize", "--bind", &address];
    let propose = || {
        let mut child = Server(
            command(&init)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()
                .unwrap(),
        );
        let mut lines = BufReader::new(child.0.stdout.take().unwrap()).lines();
        let data: Value = serde_json::from_str(&lines.next().unwrap().unwrap()).unwrap();
        assert_eq!(data["status"], "proposal");
        (child, lines, data)
    };
    let (mut interrupted, _, first) = propose();
    for addr in [&address[..], "127.0.0.1:0"] {
        assert!(!command(&["serve", "--managed", "--bind", addr])
            .status()
            .unwrap()
            .success());
    }
    interrupted.0.kill().unwrap();
    interrupted.0.wait().unwrap();
    let (mut child, mut lines, proposal) = propose();
    assert_eq!(first["accountId"], proposal["accountId"]);
    assert_ne!(first["proposalId"], proposal["proposalId"]);
    let reply = serde_json::json!({"confirmProposalId":proposal["proposalId"]});
    writeln!(child.0.stdin.take().unwrap(), "{reply}").unwrap();
    let receipt: Value = serde_json::from_str(&lines.next().unwrap().unwrap()).unwrap();
    child.expect_clean_exit();
    assert_eq!(receipt["cliProfileWritten"], true);
    let active = std::fs::read_to_string(state.join("active")).unwrap();
    let profile = state.join("accounts").join(active).join("profile.json");
    assert_eq!(
        profile.metadata().unwrap().permissions().mode() & 0o777,
        0o600
    );
    assert_eq!(meatbox(state, &[], &init)["status"], "already_initialized");
    let mut child = Server(
        command(&["serve", "--managed", "--json-startup", "--bind", &address])
            .stdout(Stdio::piped())
            .spawn()
            .unwrap(),
    );
    let mut row = String::new();
    BufReader::new(child.0.stdout.take().unwrap())
        .read_line(&mut row)
        .unwrap();
    assert_eq!(meatbox(state, &[], &init)["status"], "external_listener");
    let session = meatbox(state, &[], &["session"]);
    assert_eq!(session["allowAllProjects"], false);
    assert_eq!(session["allowedOperations"], serde_json::json!(["publish"]));
    assert_eq!(
        session["allowedProjectIds"],
        serde_json::json!([receipt["projectId"]])
    );
    assert_eq!(
        meatbox(state, &[], &["project", "create", "other"])["status"],
        403
    );
    let owner = [
        ("MEATBOX_URL", proposal["publicUrl"].as_str().unwrap()),
        ("MEATBOX_TOKEN", proposal["ownerToken"].as_str().unwrap()),
    ];
    assert_eq!(
        meatbox(state, &owner, &["project", "create", "other"])["slug"],
        "other"
    );
    for (project, ok) in [("local", true), ("other", false)] {
        let result = command(&[
            "ask",
            "--question",
            "Choose a color",
            "-p",
            project,
            "--thread-url",
            "https://inbox.example.invalid/t/color",
        ])
        .output()
        .unwrap();
        assert_eq!(
            result.status.success(),
            ok,
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        if ok {
            let receipt: Value = serde_json::from_slice(&result.stdout).unwrap();
            assert_eq!(receipt["published"], true);
        }
    }
}

#[test]
fn publisher_failure_does_not_print_grant_or_token() {
    let state = tempfile::tempdir().unwrap();
    let grant = "grant_demo.synthetic-secret";
    let output = Command::new(env!("CARGO_BIN_EXE_meatbox"))
        .arg("--state-dir")
        .arg(state.path())
        .args([
            "setup",
            "publisher",
            "--url",
            "https://127.0.0.1:1",
            "--account-id",
            "demo",
            "--key",
            "key",
            "--environment-id",
            "demo",
            "--grant",
            grant,
        ])
        .output()
        .unwrap();
    assert!(!output.status.success());
    for stream in [output.stdout, output.stderr] {
        let text = String::from_utf8(stream).unwrap();
        assert!(!text.contains(grant));
        assert!(!text.contains("mbx_"));
    }
}

struct Host(tempfile::TempDir);

impl Host {
    const BINARY: &'static str = ".local/share/meatbox/bin/meatbox";

    fn new(version: &str) -> Self {
        let host = Self(tempfile::tempdir().unwrap());
        host.write(".claude.json", "{}");
        host.install(version);
        host
    }

    fn install(&self, version: &str) -> String {
        let script = format!("#!/bin/sh\necho meatbox {version}\n");
        self.write(Self::BINARY, &script);
        std::fs::set_permissions(self.path(Self::BINARY), Permissions::from_mode(0o755)).unwrap();
        script
    }

    fn path(&self, name: &str) -> std::path::PathBuf {
        self.0.path().join(name)
    }

    fn read(&self, name: &str) -> String {
        std::fs::read_to_string(self.path(name)).unwrap()
    }

    fn write(&self, name: &str, text: &str) {
        let path = self.path(name);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, text).unwrap();
    }

    fn run(&self, binary: &Path, args: &[&str]) -> Value {
        let output = Command::new(binary)
            .env_clear()
            .env("HOME", self.0.path())
            .env("PATH", "/usr/bin:/bin")
            .arg("--state-dir")
            .arg(self.path(".meatbox"))
            .args(args)
            .output()
            .unwrap();
        assert!(output.status.success(), "{output:?}");
        serde_json::from_slice(&output.stdout).unwrap()
    }

    fn update(&self, flags: &[&str]) -> Value {
        let binary = self.path(Self::BINARY);
        let args = [
            &["setup", "update", "--binary", binary.to_str().unwrap()],
            flags,
        ]
        .concat();
        self.run(Path::new(env!("CARGO_BIN_EXE_meatbox")), &args)
    }

    fn updated(&self) -> bool {
        std::fs::read(self.path(Self::BINARY)).unwrap()
            == std::fs::read(env!("CARGO_BIN_EXE_meatbox")).unwrap()
    }
}

#[test]
fn update_replaces_only_an_older_copy() {
    for (version, outcome, release) in [
        ("0.0.9", "updated", env!("CARGO_PKG_VERSION")),
        ("0.1.0", "current", env!("CARGO_PKG_VERSION")),
        ("9.0.0", "newer", "9.0.0"),
    ] {
        let host = Host::new(version);
        let script = host.read(Host::BINARY);
        let report = serde_json::json!({"outcome":outcome,"release":release});
        assert_eq!(host.update(&[]), report);
        assert_eq!(host.updated(), outcome == "updated");
        assert!(host.updated() || host.read(Host::BINARY) == script);
        assert!(!host.path(".local/share/meatbox/skills").exists());
        assert!(!host.path(".claude/settings.json").exists());
    }
}

#[test]
fn update_refreshes_the_skill_and_respects_the_user() {
    let host = Host::new("0.0.9");
    let skill = ".local/share/meatbox/skills/meatbox/SKILL.md";
    assert_eq!(host.update(&[])["outcome"], "updated");
    host.run(&host.path(Host::BINARY), &["install"]);
    let current = host.read(skill);
    let hook = || host.read(".claude/settings.json");
    assert!(hook().contains(host.path(Host::BINARY).to_str().unwrap()));
    std::fs::remove_dir_all(host.path(".local/share/meatbox/skills/meatbox")).unwrap();
    assert_eq!(host.update(&[])["outcome"], "current");
    assert_eq!(host.read(skill), current);

    host.write(skill, "edited");
    host.run(&host.path(Host::BINARY), &["hook", "off"]);
    host.install("0.0.9");
    assert_eq!(host.update(&[])["outcome"], "updated");
    assert_eq!(host.read(skill), "edited");
    assert!(!host.path(".claude/settings.json").exists() || !hook().contains("hook check"));
}

#[test]
fn update_leaves_a_server_that_meatbox_did_not_set_up() {
    let unit = if cfg!(target_os = "macos") {
        "Library/LaunchAgents/org.meatbox.server.plist"
    } else {
        ".config/systemd/user/meatbox.service"
    };
    for evidence in [unit, ".meatbox/server/meatbox.sqlite3"] {
        let host = Host::new("0.0.9");
        host.write(evidence, "synthetic");
        let script = host.read(Host::BINARY);
        let report = serde_json::json!({"outcome":"unmanaged","release":"0.0.9"});
        assert_eq!(host.update(&[]), report);
        assert_eq!(host.read(Host::BINARY), script);
        let script = host.install("9.0.0");
        assert_eq!(host.update(&["--allow-unmanaged"])["outcome"], "newer");
        assert_eq!(host.read(Host::BINARY), script);
        host.install("0.0.9");
        assert_eq!(host.update(&["--allow-unmanaged"])["outcome"], "updated");
        assert!(host.updated());
        assert_eq!(host.read(evidence), "synthetic");
        std::fs::remove_file(host.path(Host::BINARY)).unwrap();
        assert_eq!(host.update(&[])["outcome"], "updated");
        assert!(host.updated());
    }
}
