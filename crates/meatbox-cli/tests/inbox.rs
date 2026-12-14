use meatbox_core::{EventEnvelope, Transport};
use meatbox_harness::{AccountEvent, AccountStore, StandaloneHarnessAdapter};
use meatbox_server::{Service, Webhooks};
use serde_json::{json, Value};
use sha2::Digest;
use std::{
    ffi::OsString,
    fs,
    io::Write,
    os::unix::{ffi::OsStringExt, fs::PermissionsExt},
    path::Path,
    process::{Command, Stdio},
    time::Instant,
};

fn cli(dir: &Path) -> Command {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_meatbox"));
    cmd.current_dir(dir)
        .env_clear()
        .env("MEATBOX_STATE_DIR", dir)
        .env("PATH", "/bin:/usr/bin");
    cmd
}

fn run(cmd: &mut Command, code: i32) -> Value {
    let start = Instant::now();
    let output = cmd.output().unwrap();
    let first = cmd.get_args().next().unwrap();
    if matches!(first.to_str(), Some("context" | "check" | "--help")) {
        println!("cold {first:?} {:?}", start.elapsed());
    }
    let error = String::from_utf8_lossy(&output.stderr);
    assert_eq!(output.status.code(), Some(code), "{first:?} {error}");
    if code == 0 {
        assert!(error.is_empty(), "{error}");
        if first == "--help" {
            return Value::Null;
        }
        serde_json::from_slice(&output.stdout).unwrap()
    } else {
        assert!(output.stdout.is_empty());
        assert_eq!(error.lines().count(), 1);
        serde_json::from_str(&error).unwrap()
    }
}

#[test]
fn argument_errors() {
    let dir = tempfile::tempdir().unwrap();
    for args in [
        vec!["ask"],
        vec!["check", "--manifest", "x"],
        vec!["wait", "--bad"],
        vec!["unknown"],
        vec!["answer", "req"],
    ] {
        let e = run(cli(dir.path()).args(args), 2);
        assert_eq!(e["code"], "invalid_args");
        assert!(e["message"].is_string() && e["hint"].is_string());
    }
    let raw = OsString::from_vec(vec![255]);
    assert_eq!(
        run(cli(dir.path()).args(["check", "--file"]).arg(raw), 2)["code"],
        "invalid_args"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn inbox() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let server = Service::open(
        root.join("server"),
        url.clone(),
        true,
        Webhooks::AllowPrivate,
    )
    .await
    .unwrap();
    let token = server.bootstrap_token.clone().unwrap();
    let task = tokio::spawn(server.serve(listener));
    let call = |args: &[&str]| run(cli(root).args(args), 0);
    let t3 = || {
        let mut cmd = cli(root);
        cmd.env("T3CODE_THREAD_ID", "thread")
            .env("T3CODE_ENVIRONMENT_ID", "test");
        cmd
    };
    let offer = run(
        cli(root)
            .env("MEATBOX_URL", &url)
            .env("MEATBOX_TOKEN", token)
            .args(["pair", "create"]),
        0,
    );
    let uri = offer["pairingUri"].as_str().unwrap();
    call(&["pair", "inspect", uri]);
    let joined = call(&["join", uri]);
    let project = call(&["project", "create", "demo"]);
    let other = call(&["project", "create", "other"]);
    let unresolved = call(&["context"]);
    assert_eq!(unresolved["project"], Value::Null);
    assert_eq!(unresolved["projectAmbiguous"], true);
    assert_eq!(unresolved["availableProjects"], json!(["demo", "other"]));
    assert_eq!(unresolved["accountId"], joined["accountId"]);
    assert!(unresolved["hint"].as_str().unwrap().contains("-p <slug>"));
    assert_eq!(
        run(cli(root).args(["ask", "--question", "Which?"]), 2)["code"],
        "project_ambiguous"
    );
    fs::write(
        root.join("request.json"),
        r#"{"presentation":{"question":"Which?"},"interaction":{"kind":"response"}}"#,
    )
    .unwrap();
    assert_eq!(
        run(cli(root).args(["check", "--file", "request.json"]), 2)["issues"][0]["code"],
        "project_ambiguous"
    );
    call(&["project", "bind", "-p", "demo", "--here"]);
    call(&["project", "alias", "-p", "demo", "kit"]);
    let ctx = call(&["context"]);
    assert_eq!(ctx["projectId"], project["projectId"]);
    let cid = ctx["conversationId"].as_str().unwrap();
    assert_eq!(call(&["context", "-p", "kit"])["conversationId"], cid);
    call(&["--help"]);
    let mut data = json!({"presentation":{"question":"Which interval?"},
        "interaction":{"kind":"response"},"evidence":{"attachments":[{"path":"proof.txt"}]}});
    fs::write(root.join("request.json"), data.to_string()).unwrap();
    assert_eq!(
        run(cli(root).args(["check", "--file", "request.json"]), 2)["pass"],
        false
    );
    fs::write(root.join("proof.txt"), "abc").unwrap();
    let check = call(&["check", "--file", "request.json"]);
    assert_eq!(check["pass"], true);
    let digest = "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    assert_eq!(check["files"][0]["digest"], digest);
    assert_eq!(check["routeReady"], true);
    fs::write(root.join("a.svg"), "<svg/>").unwrap();
    let mut visual = json!({"project":"demo","presentation":{"question":"Use A?"},
        "interaction":{"kind":"response"},"evidence":{"attachments":[
            {"id":"a","availability":{"kind":"present","path":"a.svg"}}]}});
    let manifest = root.join("visual.json");
    fs::write(&manifest, visual.to_string()).unwrap();
    let checked = call(&["check", "-p", "demo", "--file", "visual.json"]);
    assert_eq!(checked["projectId"], project["projectId"]);
    let override_project = call(&[
        "check",
        "--explicit-project",
        "other",
        "--file",
        "visual.json",
    ]);
    assert_eq!(override_project["projectId"], other["projectId"]);
    let file = &checked["files"][0];
    assert_eq!(file["mediaType"], "image/svg+xml");
    assert_eq!(file["byteSize"], 6);
    assert_eq!(
        file["digest"],
        format!("sha256:{}", hex::encode(sha2::Sha256::digest(b"<svg/>")))
    );
    let submitted = call(&["ask", "-p", "demo", "--file", "visual.json"]);
    let attachment = &submitted["request"]["evidence"]["attachments"][0];
    assert_eq!(attachment["availability"]["digest"], file["digest"]);
    assert!(attachment["availability"].get("path").is_none());
    visual["evidence"]["attachments"][0]["availability"]["digest"] = json!(digest);
    fs::write(&manifest, visual.to_string()).unwrap();
    assert_eq!(
        run(cli(root).args(["check", "--file", "visual.json"]), 2)["issues"][0]["code"],
        "digest_mismatch"
    );
    let ask = [
        "ask",
        "--question",
        "Which interval?",
        "--choice",
        "d:Daily:Show each day",
        "--recommend",
        "d",
        "--scope",
        "mobile",
        "--scope",
        "web",
        "--option",
        "w:Weekly",
        "--attach",
        "proof.txt",
        "--idempotency-key",
        "interval",
        "--expires-in",
        "600",
    ];
    let receipt = call(&ask);
    let choice = &receipt["request"]["interaction"];
    assert_eq!(choice["choices"][0]["effect"], "Show each day");
    assert_eq!(choice["choices"][1]["effect"], "Weekly");
    assert_eq!(choice["recommendedChoiceId"], "d");
    assert_eq!(choice["optionalScopes"], json!(["mobile", "web"]));
    assert_eq!(
        receipt["request"]["evidence"]["attachments"][0]["availability"]["digest"],
        digest
    );
    let id = receipt["requestId"].as_str().unwrap();
    assert_eq!(call(&ask)["replayed"], true);
    let account = joined["accountId"].as_str().unwrap();
    let get = ["get", &format!("--account={account}"), "--", id];
    assert_eq!(call(&get)["request"]["revision"]["state"], "open");
    assert_eq!(
        run(cli(root).args(["get", "--account=acct_other", "--", id]), 5)["code"],
        "account_unknown"
    );
    assert_eq!(
        call(&["list", "--state", "open", "-p", "demo"])["requests"][0]["requestId"],
        id
    );
    assert_eq!(
        call(&["search", "interval", "-p", "kit"])["requests"][0]["requestId"],
        id
    );
    assert_eq!(
        call(&["search", "interval", "-p", "other"])["requests"],
        json!([])
    );
    assert_eq!(
        run(cli(root).args(["wait", id, "--timeout", "0"]), 4)["code"],
        "timeout"
    );
    let back = call(&["ask-back", id, "--base-revision", "1", "Why?"]);
    let evt = back["event"]["eventId"].as_str().unwrap();
    assert_eq!(call(&["wait", id, "--timeout", "1"])["eventId"], evt);
    call(&["reply", id, "--event", evt, "Daily reveals outages."]);
    call(&["ack", evt]);
    let answer = call(&["answer", id, "--choice", "d"]);
    assert_eq!(
        run(cli(root).args(["answer", id, "--choice", "w"]), 3)["code"],
        "already_answered"
    );
    let ack = call(&["wait", id, "--timeout", "2", "--ack"]);
    assert_eq!(ack["eventId"], answer["event"]["eventId"]);
    assert_eq!(ack["delivery"], "acknowledged");
    let second = call(&["ask", "--file", "request.json"]);
    let id = second["requestId"].as_str().unwrap();
    let answer = call(&["answer", id, "--text", "Daily"]);
    run(
        cli(root).args(["listen", "--once", "--exec", "/bin/false"]),
        1,
    );
    let listen = [
        "listen",
        "--once",
        "--conversation",
        cid,
        "--lease-seconds",
        "3",
        "--exec",
        "/bin/sh",
        "--",
        "-c",
        r#"cat >> wakes
sleep 3
"$1" listen --once --exec /bin/false > concurrent"#,
        "hook",
        env!("CARGO_BIN_EXE_meatbox"),
    ];
    assert_eq!(call(&listen)["delivery"], "acknowledged");
    assert_eq!(
        serde_json::from_slice::<Value>(&fs::read(root.join("concurrent")).unwrap()).unwrap(),
        json!({"events":[]})
    );
    let wake = fs::read_to_string(root.join("wakes")).unwrap();
    let woke: Value = serde_json::from_str(&wake).unwrap();
    assert_eq!(woke["eventId"], answer["event"]["eventId"]);
    assert_eq!(woke["account"], account);
    assert_eq!(
        woke["nextCommand"],
        json!(["meatbox", "get", format!("--account={account}"), "--", id])
    );
    let third = call(&["ask", "--question", "Which build?"]);
    let id = third["requestId"].as_str().unwrap();
    let answer = call(&["answer", id, "--text", "Latest"]);
    let event: EventEnvelope = serde_json::from_value(answer["event"].clone()).unwrap();
    let store = AccountStore::open(root, account.parse().unwrap()).unwrap();
    let record = store.route(&event.conversation_id).unwrap().unwrap();
    let adapter = StandaloneHarnessAdapter::new(
        Some(event.owner_consumer_id.clone()),
        Some(Transport::OutboundConsumer),
        None,
    );
    let mut fetched = AccountEvent {
        account: account.parse().unwrap(),
        event,
    };
    let receipt = store
        .deliver(
            &adapter,
            &record,
            &id.parse().unwrap(),
            &fetched,
            None,
            |_| Ok(()),
        )
        .unwrap();
    store.acknowledge(&receipt, &mut fetched).unwrap();
    assert_eq!(call(&listen)["delivery"], "acknowledged");
    assert_eq!(fs::read_to_string(root.join("wakes")).unwrap(), wake);
    let saved = root
        .join("accounts")
        .join(fs::read_to_string(root.join("active")).unwrap());
    let mode = |path: &Path| fs::metadata(path).unwrap().permissions().mode() & 0o777;
    for name in [
        "profile.json",
        "profile.lock",
        "routes.json",
        "state.lock",
        "standalone-owner",
    ] {
        assert_eq!(mode(&saved.join(name)), 0o600, "{name}");
    }
    for dir in [
        root.join("accounts"),
        saved.clone(),
        saved.join("conversations"),
    ] {
        assert_eq!(mode(&dir), 0o700, "{dir:?}");
    }
    for entry in fs::read_dir(saved.join("conversations")).unwrap() {
        assert_eq!(mode(&entry.unwrap().path()), 0o600);
    }
    let check_t3 = || run(t3().args(["check", "--file", "request.json"]), 0);
    let checked = check_t3();
    assert_eq!(checked["pass"], true);
    assert_eq!(checked["routeReady"], false);
    assert!(checked["routeHint"]
        .as_str()
        .unwrap()
        .contains("schedule_task"));
    let poll = run(
        t3().args([
            "ask",
            "--poll",
            "--question",
            "Poll?",
            "--conversation",
            "poll",
        ]),
        0,
    );
    assert_eq!(poll["request"]["returnRoute"]["transport"], "pollOnly");
    let output = t3().args(["ask", "--question", "Ship?"]).output().unwrap();
    assert!(output.status.success());
    let stage: Value = serde_json::from_slice(&output.stdout).unwrap();
    let warning = String::from_utf8(output.stderr).unwrap();
    assert_eq!(warning.lines().count(), 1);
    assert_eq!(stage["nextAction"], warning.trim());
    assert!(warning.contains("schedule_task"));
    assert_eq!(stage["state"], "staged");
    assert_eq!(stage["published"], false);
    assert_eq!(stage["setup"]["argv"][4], stage["requestId"]);
    let id = stage["requestId"].as_str().unwrap();
    assert!(warning.contains(&format!("--publish {id} --revision 1")));
    let missing = run(t3().args(["publish", id, "--revision", "1"]), 2);
    assert_eq!(missing["hint"], checked["routeHint"]);
    assert_eq!(
        run(t3().args(["connect", "t3"]), 2)["hint"],
        missing["hint"]
    );
    let published = run(
        t3().args([
            "connect",
            "t3",
            "--webhook-url",
            "http://127.0.0.1:1/hook",
            "--publish",
            id,
            "--revision",
            "1",
        ]),
        0,
    );
    assert_eq!(published["state"], "open");
    assert_eq!(check_t3()["routeReady"], true);
    assert_eq!(
        run(t3().args(["ask", "--question", "Again?"]), 0)["state"],
        "open"
    );
    let answer = call(&["answer", id, "--text", "Ship"]);
    let cid = stage["conversationId"].as_str().unwrap();
    call(&["handoff", cid, "--to-owner", "worker"]);
    let pending = call(&["wait", id, "--timeout", "1", "--ack"]);
    assert_eq!(pending["ownerConsumerId"], "worker");
    assert_eq!(pending["eventId"], answer["event"]["eventId"]);
    assert_eq!(
        call(&[
            "ready",
            "--title",
            "Report",
            "--summary",
            "Done",
            "--attach",
            "proof.txt"
        ])["state"],
        "reference"
    );
    let grant = call(&[
        "request-permission",
        "-p",
        "demo",
        "--explicit-project",
        "--action",
        "Print",
        "--payer",
        "Studio",
        "--vendor",
        "Printer",
        "--unit",
        "proof",
        "--quantity",
        "2",
        "--per-item-cap",
        "USD:3.00",
        "--total-cap",
        "USD:6.00",
        "--input-digest",
        digest,
        "--refusal-outcome",
        "Skip",
        "--executor",
        "printer-agent",
        "--batch-id",
        "print-2",
        "--batch-revision",
        "2",
        "--batch-digest",
        digest,
        "--expires-at",
        "2099-01-01T00:00:00Z",
    ]);
    assert_eq!(grant["request"]["authority"]["kind"], "explicitGrant");
    let permission = &grant["request"]["interaction"];
    assert_eq!(permission["executorId"], "printer-agent");
    assert_eq!(permission["batchId"], "print-2");
    assert_eq!(permission["batchRevision"], 2);
    assert_eq!(permission["batchDigest"], digest);
    assert_eq!(
        grant["request"]["revision"]["expiresAt"],
        "2099-01-01T00:00:00Z"
    );
    let mut child = cli(root)
        .args(["ask", "--file", "-", "--staged"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(data.to_string().as_bytes())
        .unwrap();
    let result = child.wait_with_output().unwrap();
    assert!(result.status.success());
    let staged: Value = serde_json::from_slice(&result.stdout).unwrap();
    let id = staged["requestId"].as_str().unwrap();
    call(&["publish", id, "--revision", "1"]);
    data["changeSummary"] = json!("Updated proof");
    fs::write(root.join("proof.txt"), "new proof").unwrap();
    fs::write(root.join("update.json"), data.to_string()).unwrap();
    assert_eq!(
        call(&[
            "revise",
            id,
            "--expected-revision",
            "1",
            "--file",
            "update.json"
        ])["revision"],
        2
    );
    assert_eq!(
        run(
            cli(root).args(["cancel", id, "--base-revision", "1", "--reason", "obsolete"]),
            3
        )["code"],
        "stale_revision"
    );
    call(&[
        "cancel",
        id,
        "--base-revision",
        "2",
        "--reason",
        "obsolete",
        "--handled-elsewhere",
    ]);
    let file_request = call(&["ask", "--question", "Which color?"]);
    let id = file_request["requestId"].as_str().unwrap();
    let submission = json!({"requestId":id,"idempotencyKey":"color","baseRevision":1,
        "answer":{"kind":"response","text":"Blue","wrapUp":false}});
    fs::write(root.join("answer.json"), submission.to_string()).unwrap();
    call(&["answer", id, "--file", "answer.json"]);
    assert_eq!(call(&["listen", "--once", "--jsonl"])["requestId"], id);
    call(&["session"]);
    call(&["project", "list"]);
    call(&["token", "list"]);
    let issued = call(&["token", "create"]);
    call(&["token", "revoke", issued["credentialId"].as_str().unwrap()]);
    run(
        cli(root)
            .env("MEATBOX_URL", &url)
            .env("MEATBOX_TOKEN", issued["token"].as_str().unwrap())
            .arg("session"),
        5,
    );
    task.abort();
    let _ = task.await;
    assert_eq!(call(&["context"])["projectId"], project["projectId"]);
    call(&["check", "--file", "request.json"]);
}

#[test]
fn offline_examples() {
    let dir = tempfile::tempdir().unwrap();
    for kind in [
        "choice",
        "permission",
        "rate",
        "subset",
        "approval",
        "blinded_study",
        "visual_comparison",
        "open_response",
        "ask_back",
        "staged_then_publish",
        "artifact",
    ] {
        let data = run(cli(dir.path()).args(["example", kind]), 0);
        fs::write(dir.path().join("example.json"), data.to_string()).unwrap();
        let at = data["revision"]["updatedAt"].as_str().unwrap();
        assert_eq!(
            run(
                cli(dir.path()).args(["check", "--file", "example.json", "--now", at]),
                0
            )["pass"],
            true
        );
    }
}
