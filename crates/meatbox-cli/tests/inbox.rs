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

const LINK: &str = "https://inbox.example.invalid/t/test";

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
    let digest = format!("sha256:{}", "a".repeat(64));
    let grant = |cap: &'static str| {
        let mut args = vec![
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
            "sheet",
            "--quantity",
            "1",
            "--refusal-outcome",
            "Skip",
            "--input-digest",
            &digest,
            "--executor",
            "x",
            "--batch-id",
            "b",
            "--batch-revision",
            "1",
            "--total-cap",
        ];
        args.push(cap);
        args
    };
    let mut bare_cap = grant("6.00");
    bare_cap.extend(["--batch-digest", &digest]);
    for args in [
        vec!["ask"],
        vec!["check", "--manifest", "x"],
        vec!["wait", "--bad"],
        vec!["unknown"],
        vec!["answer", "req"],
        grant("USD:6.00"),
        bare_cap,
    ] {
        let e = run(cli(dir.path()).args(args), 2);
        assert_eq!(e["code"], "invalid_args");
        assert!(e["message"].is_string() && e["hint"].is_string());
    }
    let raw = OsString::from_vec(vec![255]);
    let unread = run(cli(dir.path()).args(["check", "--file"]).arg(&raw), 2);
    assert_eq!(unread["code"], "validation_failed");
    assert_eq!(unread["issues"][0]["code"], "invalid_manifest");
    assert_eq!(
        run(cli(dir.path()).args(["ask", "--question"]).arg(&raw), 2)["code"],
        "invalid_args"
    );
    run(
        cli(dir.path())
            .arg("--state-dir")
            .arg(dir.path().join(&raw))
            .args(["example", "single_choice"]),
        0,
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn cli_comparisons_expand_manifest_and_flag_forms() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    run(
        env_cli(root, &url, &token).args(["project", "create", "demo"]),
        0,
    );
    let png = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR\0\0\0\x02\0\0\0\x03\x08\x06\0\0\0\0\0\0\0";
    fs::write(root.join("before.png"), png).unwrap();
    fs::write(root.join("after.png"), png).unwrap();
    let manifest = json!({"presentation":{"question":"Which pair?","threadUrl":LINK},
        "interaction":{"kind":"choice","allowCustomResponse":false,"optionalScopes":[],"choices":[
            {"id":"keep","label":"Keep","effect":"Keep it","attachmentIds":[]},
            {"id":"build","label":"Build","effect":"Build it","attachmentIds":[]}]},
        "comparisons":[{"name":"Phone","before":"before.png","after":"after.png","changes":"Daily labels"}]});
    fs::write(root.join("comparison.json"), manifest.to_string()).unwrap();
    let checked = run(
        env_cli(root, &url, &token).args(["check", "-p", "demo", "--file", "comparison.json"]),
        0,
    );
    assert_eq!(checked["pass"], true, "{checked}");
    assert_eq!(checked["files"].as_array().unwrap().len(), 2);

    let mut bare = manifest.clone();
    for choice in bare["interaction"]["choices"].as_array_mut().unwrap() {
        choice.as_object_mut().unwrap().remove("attachmentIds");
    }
    fs::write(root.join("bare.json"), bare.to_string()).unwrap();
    let checked = run(
        env_cli(root, &url, &token).args(["check", "-p", "demo", "--file", "bare.json"]),
        0,
    );
    assert_eq!(checked["pass"], true, "{checked}");

    let short = run(
        env_cli(root, &url, &token).args([
            "ask",
            "-p",
            "demo",
            "--question",
            "Which pair?",
            "--compare",
            "Phone|before.png|after.png",
            "--choice",
            "keep:Keep",
            "--choice",
            "build:Build",
        ]),
        2,
    );
    assert_eq!(
        short["issues"][0]["message"],
        "pair \"Phone\" requires a non-blank changes."
    );
    assert!(short["issues"][0]["fix"]
        .as_str()
        .unwrap()
        .contains("--compare 'Name|BEFORE|AFTER|CHANGES'"));

    let mut missing = manifest.clone();
    missing["comparisons"][0]["before"] = json!("gone.png");
    fs::write(root.join("missing.json"), missing.to_string()).unwrap();
    let rejected = run(
        env_cli(root, &url, &token).args(["check", "-p", "demo", "--file", "missing.json"]),
        2,
    );
    let message = rejected["issues"][0]["message"].as_str().unwrap();
    assert!(message.contains("pair \"Phone\" before"), "{message}");
    assert!(
        message
            .split_whitespace()
            .any(|word| word.starts_with('/') && word.contains("gone.png")),
        "{message}"
    );

    let mut repeated = manifest.clone();
    repeated["evidence"] = json!({"attachments":[{"id":"copy","path":"before.png"}]});
    fs::write(root.join("repeated.json"), repeated.to_string()).unwrap();
    let rejected = run(
        env_cli(root, &url, &token).args(["check", "-p", "demo", "--file", "repeated.json"]),
        2,
    );
    assert_eq!(
        rejected["issues"][0]["code"], "repeated_comparison_image",
        "{rejected}"
    );
    assert!(rejected["issues"][0]["message"]
        .as_str()
        .unwrap()
        .contains("pair \"Phone\""));

    let flagged = run(
        env_cli(root, &url, &token).args([
            "ask",
            "-p",
            "demo",
            "--thread-url",
            LINK,
            "--question",
            "Which pair?",
            "--compare",
            "Phone|before.png|after.png|Daily labels",
            "--choice",
            "keep:Keep:Keep it",
            "--choice",
            "build:Build:Build it",
        ]),
        0,
    );
    assert_eq!(
        flagged["request"]["interaction"]["comparisonManifest"]["pairs"][0]["name"],
        "Phone"
    );
    task.abort();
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
    let task = tokio::spawn(server.serve(listener, std::future::pending()));
    let call = |args: &[&str]| run(cli(root).args(args), 0);
    let t3 = || {
        let mut cmd = cli(root);
        cmd.env("T3CODE_THREAD_ID", "thread")
            .env("T3CODE_PROJECT_ID", "project")
            .env("T3CODE_ENVIRONMENT_ID", "test");
        cmd
    };
    let offer = run(
        cli(root)
            .env("MEATBOX_URL", &url)
            .env("MEATBOX_TOKEN", &token)
            .args(["pair", "create"]),
        0,
    );
    let uri = offer["pairingUri"].as_str().unwrap();
    call(&["pair", "inspect", uri]);
    let joined = call(&["join", uri]);
    let project = call(&["project", "create", "demo"]);
    install_t3(&url, &token, &project);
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
    let mut data = json!({"presentation":{"question":"Which interval?", "threadUrl": LINK},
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
    let mut visual = json!({"project":"demo","presentation":{"question":"Use A?", "threadUrl":LINK},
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
        "--thread-url",
        LINK,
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
    let account = joined["accountId"].as_str().unwrap();
    let assert_links = |value: &Value, id: &str| {
        assert_eq!(
            value["cardUrl"],
            format!("meatbox://request?account={account}&id={id}")
        );
        assert_eq!(
            value["openUrl"],
            format!("https://meatbox.app/request#account={account}&id={id}")
        );
    };
    assert_links(&receipt, id);
    let retry = call(&ask);
    assert_eq!(retry["replayed"], true);
    assert_links(&retry, id);
    let get = ["get", &format!("--account={account}"), "--", id];
    let detail = call(&get);
    assert_eq!(detail["request"]["revision"]["state"], "open");
    assert_links(&detail, id);
    assert_eq!(
        run(cli(root).args(["get", "--account=acct_other", "--", id]), 5)["code"],
        "account_unknown"
    );
    for result in [
        call(&["list", "--state", "open", "-p", "demo"]),
        call(&["search", "interval", "-p", "kit"]),
    ] {
        let item = &result["requests"][0];
        assert_eq!(item["requestId"], id);
        assert_links(item, id);
    }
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
    let third = call(&["ask", "--thread-url", LINK, "--question", "Which build?"]);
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
    for name in ["profile.json", "profile.lock", "routes.json", "state.lock"] {
        assert_eq!(mode(&saved.join(name)), 0o600, "{name}");
    }
    let owners: Vec<_> = fs::read_dir(&saved)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .filter(|path| {
            path.file_name()
                .unwrap()
                .to_str()
                .unwrap()
                .starts_with("standalone-owner-")
        })
        .collect();
    assert_eq!(owners.len(), 1);
    assert_eq!(mode(&owners[0]), 0o600);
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
            TASK_URL,
            "--scheduled-task-id",
            "task",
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
    let ready = call(&[
        "ready",
        "--title",
        "Report",
        "--summary",
        "Done",
        "--attach",
        "proof.txt",
    ]);
    assert_eq!(ready["state"], "reference");
    assert!(ready["request"]["presentation"]["threadUrl"].is_null());
    assert_links(&ready, ready["requestId"].as_str().unwrap());
    let grant = call(&[
        "request-permission",
        "--thread-url",
        LINK,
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
    assert_links(&grant, grant["requestId"].as_str().unwrap());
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
    let file_request = call(&["ask", "--thread-url", LINK, "--question", "Which color?"]);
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
        let checked = run(
            cli(dir.path()).args(["check", "--file", "example.json", "--now", at]),
            0,
        );
        assert_eq!(checked["pass"], true);
        assert_eq!(checked["warnings"], json!([]), "{kind}");
    }
}

#[test]
fn creation_examples() {
    use std::collections::BTreeSet;
    let dir = tempfile::tempdir().unwrap();
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../skills/meatbox/references/examples/create");
    let mut names = BTreeSet::new();
    for entry in fs::read_dir(&root).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().is_none_or(|ext| ext != "json") {
            continue;
        }
        let name = path.file_stem().unwrap().to_str().unwrap();
        names.insert(name.to_owned());
        let manifest: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        assert!(manifest.get("identity").is_none());
        let checked = run(cli(dir.path()).args(["check", "--file"]).arg(&path), 0);
        assert_eq!(checked["pass"], true, "{name}");
        assert_eq!(checked["issues"], json!([]), "{name}");
        assert_eq!(checked["warnings"], json!([]), "{name}");
        let files = checked["files"].as_array().unwrap();
        let items = manifest["evidence"]["attachments"]
            .as_array()
            .cloned()
            .unwrap_or_default();
        if manifest.get("comparisons").is_none() {
            assert_eq!(files.len(), items.len());
        }
        let interaction = &manifest["interaction"];
        let choices = &interaction["choices"];
        let nonblank = |value: &Value| value.as_str().is_some_and(|s| !s.trim().is_empty());
        let image = |id: &Value| {
            items
                .iter()
                .any(|a| a["id"] == *id && a["mediaType"] == "image/png")
        };
        match name {
            "advisory_choice" => {
                assert_eq!(interaction["kind"], "choice");
                assert!(nonblank(&interaction["recommendedChoiceId"]));
                assert!(files.is_empty());
            }
            "before_after" | "marks_answer" => {
                assert_eq!(files.len(), 2);
                assert!(manifest["comparisons"].is_array());
            }
            "phone_desktop" => {
                let count = if name == "before_after" { 1 } else { 2 };
                let pairs = interaction["comparisonManifest"]["pairs"]
                    .as_array()
                    .unwrap();
                assert_eq!(pairs.len(), count);
                assert_eq!(manifest["evidence"]["declaredItemCount"], count);
                assert_eq!(files.len(), 2 * count);
                assert_eq!(
                    files
                        .iter()
                        .map(|v| v["digest"].as_str().unwrap())
                        .collect::<BTreeSet<_>>()
                        .len(),
                    files.len()
                );
                let mut ids = BTreeSet::new();
                for pair in pairs {
                    for key in ["beforeAttachmentId", "afterAttachmentId"] {
                        assert!(image(&pair[key]));
                        assert!(ids.insert(pair[key].as_str().unwrap()));
                    }
                }
                if count == 2 {
                    assert!(pairs
                        .iter()
                        .any(|pair| pair["isException"] == true
                            && nonblank(&pair["exceptionSummary"])));
                }
                assert_eq!(choices[0]["requiresFullCoverage"], true);
                assert_ne!(choices[1]["requiresFullCoverage"], true);
            }
            "visual_alternatives" => {
                assert!(interaction.get("comparisonManifest").is_none());
                assert_eq!(files.len(), 2);
                for choice in choices.as_array().unwrap() {
                    assert!(nonblank(&choice["label"]) && image(&choice["attachmentIds"][0]));
                }
            }
            "html_brief" => {
                assert_eq!(files.len(), 1);
                assert_eq!(files[0]["mediaType"], "text/html");
                let brief = &items[0]["webBrief"];
                assert_eq!(brief["desktopPreferred"], false);
                assert_eq!(brief["minimumWidthPt"], 640);
                assert!(nonblank(&brief["mobileSummary"]));
                assert_eq!(brief["allowedFocusIds"], json!([]));
                let html =
                    fs::read_to_string(root.join(items[0]["path"].as_str().unwrap())).unwrap();
                let head = html.split_once("</head>").unwrap().0;
                assert!(head.contains(r#"<meta name="meatbox-theme" content="tokens base">"#));
                for needle in [
                    "var(--card)",
                    "var(--ink)",
                    "var(--ink-2)",
                    "var(--line)",
                    r#"<table class="compare-table">"#,
                    "<td>",
                ] {
                    assert!(html.contains(needle), "{needle}");
                }
            }
            "permission" => {
                assert_eq!(interaction["kind"], "permission");
                assert_eq!(manifest["explicitProjectConfirmed"], true);
                assert!(nonblank(&manifest["project"]) && nonblank(&manifest["expiresAt"]));
                assert!(nonblank(&interaction["totalCap"]["amount"]));
                assert!(nonblank(&interaction["refusalOutcome"]));
            }
            "open_response" => {
                assert_eq!(interaction["kind"], "response");
                assert!(nonblank(&manifest["presentation"]["lead"]));
                assert!(nonblank(&interaction["promptHint"]));
                assert!(nonblank(&interaction["suggestedNextSteps"][0]));
                assert!(files.is_empty());
            }
            _ => {}
        }
    }
    for name in [
        "advisory_choice",
        "before_after",
        "marks_answer",
        "pinned_before",
        "phone_desktop",
        "visual_alternatives",
        "html_brief",
        "permission",
        "open_response",
    ] {
        assert!(names.contains(name), "missing {name}");
    }
}

async fn serve(dir: &Path) -> (String, String, tokio::task::JoinHandle<()>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let server = Service::open(dir.to_owned(), url.clone(), true, Webhooks::AllowPrivate)
        .await
        .unwrap();
    let token = server.bootstrap_token.clone().unwrap();
    let task = tokio::spawn(async move {
        server
            .serve(listener, std::future::pending())
            .await
            .unwrap()
    });
    (url, token, task)
}

fn join(state: &Path, url: &str, token: &str) -> Value {
    fs::create_dir_all(state).unwrap();
    let offer = run(
        cli(state)
            .env("MEATBOX_URL", url)
            .env("MEATBOX_TOKEN", token)
            .args(["pair", "create"]),
        0,
    );
    run(
        cli(state).args(["join", offer["pairingUri"].as_str().unwrap()]),
        0,
    )
}

fn staged(cmd: &mut Command) -> Value {
    let output = cmd.output().unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

fn slugs(listed: &Value) -> Vec<&str> {
    listed["projects"]
        .as_array()
        .unwrap()
        .iter()
        .map(|p| p["slug"].as_str().unwrap())
        .collect()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn account_selection() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url_a, token_a, a) = serve(&root.join("a")).await;
    let (url_b, token_b, b) = serve(&root.join("b")).await;
    let (saved, fresh, writer) = (root.join("s"), root.join("t"), root.join("u"));
    fs::create_dir_all(&fresh).unwrap();
    fs::create_dir_all(&writer).unwrap();
    let account = join(&saved, &url_a, &token_a)["accountId"]
        .as_str()
        .unwrap()
        .to_owned();
    let selected = format!("--account={account}");
    let env = |state: &Path, url: &str, token: &str| {
        let mut cmd = cli(state);
        cmd.env("MEATBOX_URL", url).env("MEATBOX_TOKEN", token);
        cmd
    };
    run(
        env(&writer, &url_a, &token_a).args(["project", "create", "late"]),
        0,
    );
    run(
        cli(&saved).args(["project", "alias", "-p", "late", "tardy"]),
        0,
    );
    run(
        env(&saved, &url_b, &token_b).args([selected.as_str(), "project", "create", "alpha"]),
        0,
    );
    assert!(slugs(&run(cli(&saved).args(["project", "list"]), 0)).contains(&"alpha"));
    let mismatch = run(
        env(&fresh, &url_b, &token_b).args([selected.as_str(), "project", "create", "beta"]),
        5,
    );
    assert_eq!(mismatch["code"], "account_mismatch");
    let listed = run(env(&fresh, &url_b, &token_b).args(["project", "list"]), 0);
    assert!(!slugs(&listed).contains(&"alpha"));
    assert!(!slugs(&listed).contains(&"beta"));
    run(
        env(&fresh, &url_b, &token_b).args(["project", "create", "bravo"]),
        0,
    );
    run(env(&fresh, &url_b, &token_b).arg("context"), 0);
    assert_eq!(
        run(
            env(&fresh, &url_b, &token_b).args([selected.as_str(), "context"]),
            5
        )["code"],
        "account_mismatch"
    );
    a.abort();
    b.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn t3_routing() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    let project = run(cli(root).args(["project", "create", "demo"]), 0);
    install_t3(&url, &token, &project);
    let thread = |id: &str| {
        let mut cmd = cli(root);
        cmd.env("T3CODE_THREAD_ID", id)
            .env("T3CODE_PROJECT_ID", "project")
            .env("T3CODE_ENVIRONMENT_ID", "test");
        cmd
    };
    let ask = ["ask", "--question", "Ship?", "--idempotency-key", "ship"];
    let first = staged(thread("x").args(ask));
    assert_eq!(first["state"], "staged");
    let id = first["requestId"].as_str().unwrap();
    let publish = [
        "connect",
        "t3",
        "--webhook-url",
        TASK_URL,
        "--scheduled-task-id",
        "task",
        "--publish",
        id,
        "--revision",
        "1",
    ];
    assert_eq!(run(thread("x").args(publish), 0)["state"], "open");
    assert_eq!(run(thread("x").args(publish), 0)["replayed"], true);
    let retried = run(thread("x").args(ask), 0);
    assert_eq!(retried["state"], "open");
    assert_eq!(retried["requestId"], id);
    assert_eq!(retried["replayed"], true);
    let conflict = run(
        thread("x").args([
            "ask",
            "--question",
            "Different?",
            "--idempotency-key",
            "ship",
        ]),
        3,
    );
    assert_eq!(conflict["code"], "idempotency_key_conflict");
    let taken = ["connect", "t3", "--webhook-url", TASK_URL];
    assert_eq!(run(thread("y").args(taken), 3)["code"], "conflict");
    let own = ["connect", "t3", "--webhook-url", "http://127.0.0.1:1/y"];
    assert_eq!(run(thread("y").args(own), 0)["routeVersion"], 1);
    let before = run(cli(root).arg("list"), 0)["requests"].clone();
    let reused = run(
        thread("z")
            .env("T3CODE_WEBHOOK_URL", TASK_URL)
            .args(["ask", "--question", "Reuse?"]),
        3,
    );
    assert_eq!(reused["code"], "conflict");
    assert_eq!(run(cli(root).arg("list"), 0)["requests"], before);
    let waiting = staged(thread("w").args(["ask", "--question", "Hand off?"]));
    let cid = waiting["conversationId"].as_str().unwrap();
    let moved = run(
        thread("v").args([
            "connect",
            "t3",
            "--handoff",
            cid,
            "--webhook-url",
            "http://127.0.0.1:1/v",
        ]),
        0,
    );
    assert_eq!(moved["routeVersion"], 2);
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn local_html_attachments() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    let call = |args: &[&str]| run(cli(root).args(args), 0);
    call(&["project", "create", "demo"]);
    let name = "ui-brief-a12b34.html";
    let png = concat!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk",
        "+A8AAQUBAScY42YAAAAASUVORK5CYII="
    );
    let html = format!(
        "<img src='data:image/png;base64,{png}'>{}<img src='data:image/png;base64,{png}'>",
        " ".repeat(450_000)
    );
    fs::write(root.join(name), &html).unwrap();
    let digest = format!("sha256:{}", hex::encode(sha2::Sha256::digest(&html)));
    let summary = format!("Review the design. {}", "x".repeat(831));
    let weak = [
        "ask",
        "--thread-url",
        LINK,
        "-p",
        "demo",
        "--question",
        "Ship?",
        "--summary",
        &summary,
        "--choice",
        "a:approve",
        "--choice",
        "b:reject",
        "--attach",
        name,
        "--idempotency-key",
        "weak",
    ];
    let ask = call(&weak);
    let replay = call(&weak);
    assert_eq!(replay["replayed"], true);
    assert_eq!(replay["warnings"], ask["warnings"]);
    assert_eq!(
        ask["warnings"]
            .as_array()
            .unwrap()
            .iter()
            .map(|w| w["code"].as_str().unwrap())
            .collect::<Vec<_>>(),
        [
            "unstructured_summary",
            "vague_question",
            "generated_filename",
            "repeated_effect",
            "repeated_effect",
            "embedded_brief_images"
        ]
    );
    let request = &ask["request"];
    let item = &request["evidence"]["attachments"][0];
    assert_eq!(item["availability"]["digest"], digest);
    assert_eq!(
        item["webBrief"],
        json!({"desktopPreferred":false,"allowedFocusIds":[]})
    );
    assert_eq!(request["presentation"]["summary"], summary);
    assert_eq!(request["interaction"]["choices"][0]["label"], "approve");
    let file = root.join("input.json");
    fs::write(&file, request.to_string()).unwrap();
    assert_eq!(
        call(&["check", "--file", "input.json", "--html-source"])["files"],
        json!([])
    );
    for flag in [
        "--lead",
        "--context",
        "--attach",
        "--brief",
        "--attach-label",
        "--attach-description",
    ] {
        assert_eq!(
            run(
                cli(root).args(["check", "--file", "input.json", flag, name]),
                2
            )["code"],
            "invalid_args"
        );
    }
    let mut full = request.clone();
    full["evidence"]["attachments"][0]["path"] = json!(name);
    fs::write(&file, full.to_string()).unwrap();
    let verified = call(&["check", "--file", "input.json", "--html-source"]);
    assert_eq!(verified["files"][0]["digest"], digest);
    assert_eq!(verified["files"][0]["mediaType"], "text/html");
    full["evidence"]["attachments"][0]["availability"]["digest"] =
        json!(format!("sha256:{}", "0".repeat(64)));
    fs::write(&file, full.to_string()).unwrap();
    assert_eq!(
        run(cli(root).args(["check", "--file", "input.json"]), 2)["issues"][0]["code"],
        "digest_mismatch"
    );
    let mut data = json!({"project":"demo","presentation":{"question":"Ship?","threadUrl":LINK},
        "interaction":{"kind":"response"},"changeSummary":"Source",
        "evidence":{"attachments":[{"localPath":name}]}});
    let check = ["check", "--file", "input.json", "--html-source"];
    for local in [
        json!({"localPath":name}),
        json!({"path":name}),
        json!({"availability":{"path":name}}),
    ] {
        data["evidence"]["attachments"][0] = local;
        fs::write(&file, data.to_string()).unwrap();
        assert_eq!(call(&check[..3])["files"][0]["mediaType"], "text/html");
        let source = call(&check);
        assert_eq!(source["files"][0]["mediaType"], "text/plain");
        assert_eq!(source["files"][0]["digest"], digest);
    }
    let revised = call(&[
        "revise",
        ask["requestId"].as_str().unwrap(),
        "--file",
        "input.json",
        "--expected-revision",
        "1",
        "--html-source",
    ]);
    assert_eq!(revised["warnings"], call(&check)["warnings"]);
    assert_eq!(revised["warnings"][0]["code"], "vague_question");
    let source = &revised["request"]["evidence"]["attachments"][0];
    assert_eq!(source["mediaType"], "text/plain");
    assert!(source.get("webBrief").is_none());
    assert_eq!(source["availability"]["digest"], digest);
    data["evidence"]["attachments"][0]["webBrief"] =
        json!({"desktopPreferred":true,"minimumWidthPt":640,"allowedFocusIds":["hero"]});
    fs::write(&file, data.to_string()).unwrap();
    assert_eq!(run(cli(root).args(check), 2)["code"], "validation_failed");
    let declared = call(&["ask", "--file", "input.json"]);
    assert_eq!(
        declared["request"]["evidence"]["attachments"][0]["webBrief"],
        data["evidence"]["attachments"][0]["webBrief"]
    );
    data["evidence"]["attachments"][0] = json!({"path":name,"mediaType":"text/plain"});
    fs::write(&file, data.to_string()).unwrap();
    assert_eq!(call(&check[..3])["files"][0]["mediaType"], "text/plain");
    fs::write(root.join("brief"), "<h1>Daily totals</h1>").unwrap();
    fs::write(root.join("report:1.txt"), "June 4: 30%").unwrap();
    data["presentation"] = json!({"threadUrl":LINK,"question":"Which interval should we use?","lead":"Old lead",
        "context":"Old context","summary":summary});
    data["evidence"]["attachments"][0]["accessibleDescription"] =
        json!("The first week averaged 90%.");
    fs::write(&file, data.to_string()).unwrap();
    let flags = [
        "--file",
        "input.json",
        "--lead",
        "June 4 had the lowest availability.",
        "--context",
        "All other days reached 100%.",
        "--brief",
        "brief",
        "--attach-label",
        "Totals",
        "--attach",
        "report:1.txt",
        "--attach-description",
        "June 4 reached 30%.",
        "--attach-label",
        "Trend",
        "--attach-description",
        "Daily totals reveal the outage.",
    ];
    let checked = run(cli(root).arg("check").args(flags), 0);
    assert_eq!(checked["warnings"], json!([]));
    let clean = run(cli(root).arg("ask").args(flags), 0);
    assert_eq!(clean["warnings"], json!([]));
    let updated = run(
        cli(root)
            .args([
                "revise",
                ask["requestId"].as_str().unwrap(),
                "--expected-revision",
                "2",
            ])
            .args(flags),
        0,
    );
    assert_eq!(updated["warnings"], json!([]));
    for receipt in [&clean, &updated] {
        let request = &receipt["request"];
        assert_eq!(request["presentation"]["lead"], flags[3]);
        assert_eq!(request["presentation"]["context"], flags[5]);
        let items = &request["evidence"]["attachments"];
        assert_eq!(items[0]["availability"]["digest"], digest);
        assert_eq!(items[1]["label"], "Totals");
        assert_eq!(items[1]["accessibleDescription"], "June 4 reached 30%.");
        assert_eq!(items[2]["label"], "Trend");
        assert_eq!(
            items[2]["accessibleDescription"],
            "Daily totals reveal the outage."
        );
        assert_eq!(items[2]["mediaType"], "text/html");
        assert_eq!(
            items[2]["webBrief"],
            json!({"desktopPreferred":false,"allowedFocusIds":[]})
        );
    }
    for (present, appended, expected) in [
        (
            vec!["file-2"],
            vec!["--brief", "brief"],
            ["file-2", "file-1"].as_slice(),
        ),
        (
            vec!["file-1", "file-3"],
            vec!["--attach", "report:1.txt", "--brief", "brief"],
            &["file-1", "file-3", "file-2", "file-4"],
        ),
    ] {
        let mut ids = data.clone();
        ids["evidence"]["attachments"] = present
            .iter()
            .map(|id| json!({"path":name,"mediaType":"text/plain","id":id}))
            .collect();
        fs::write(root.join("ids.json"), ids.to_string()).unwrap();
        let receipt = run(
            cli(root).args(["ask", "--file", "ids.json"]).args(appended),
            0,
        );
        let items = receipt["request"]["evidence"]["attachments"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| item["id"].as_str().unwrap())
            .collect::<Vec<_>>();
        assert_eq!(items, expected);
    }
    for extra in [
        vec!["--brief", "brief", "--html-source"],
        vec!["--attach-label", "extra"],
        vec!["--attach-description", "extra"],
    ] {
        assert_eq!(
            run(cli(root).args(&check[..3]).args(extra), 2)["code"],
            "invalid_args"
        );
    }
    let reference = call(&[
        "ready",
        "--title",
        "Ship?",
        "--brief",
        "brief",
        "--attach-description",
        "Daily totals reveal the outage.",
    ]);
    assert_eq!(reference["warnings"], json!([]));
    let grant = grant_args(
        &digest,
        &[
            "--thread-url",
            LINK,
            "--batch-id",
            "proof",
            "--expires-at",
            "2099-01-01T00:00:00Z",
        ],
    );
    assert_eq!(call(&grant)["warnings"].as_array().unwrap().len(), 2);
    let mut complete = grant;
    complete.extend([
        "--if-wrong",
        "The proof may be wasted.",
        "--to-undo",
        "Cancel before printing.",
    ]);
    assert_eq!(call(&complete)["warnings"], json!([]));
    for flag in ["--if-wrong", "--to-undo"] {
        assert_eq!(
            run(
                cli(root).args(["request-permission", "--file", "input.json", flag, "x"]),
                2
            )["code"],
            "invalid_args"
        );
    }
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn standalone_submission() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    let call = |args: &[&str]| run(cli(root).args(args), 0);
    call(&["project", "create", "demo"]);
    let other = call(&["project", "create", "other"]);
    let inspected = cli(root)
        .env("MEATBOX_URL", &url)
        .args([
            "pair",
            "inspect",
            "-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        ])
        .output()
        .unwrap();
    let refused: Value = serde_json::from_slice(&inspected.stderr).unwrap();
    assert!(refused["status"].is_u64(), "{refused}");

    let empty = cli(root)
        .args(["listen", "--once", "--jsonl"])
        .output()
        .unwrap();
    assert!(empty.status.success());
    assert!(empty.stdout.is_empty());
    assert_eq!(
        run(
            cli(root).args(["listen", "--once", "--jsonl", "--exec", "/bin/true"]),
            2
        )["code"],
        "invalid_args"
    );

    let polled = call(&[
        "ask",
        "--thread-url",
        LINK,
        "-p",
        "demo",
        "--poll",
        "--conversation",
        "flags",
        "--question",
        "Poll?",
    ]);
    assert_eq!(polled["request"]["returnRoute"]["transport"], "pollOnly");
    let hooked = call(&[
        "ask",
        "--thread-url",
        LINK,
        "-p",
        "demo",
        "--webhook-url",
        "http://127.0.0.1:1/flags",
        "--conversation",
        "flags",
        "--question",
        "Hook?",
    ]);
    assert_eq!(hooked["request"]["returnRoute"]["transport"], "webhook");

    let expiring = [
        "ask",
        "--thread-url",
        LINK,
        "-p",
        "demo",
        "--question",
        "Soon?",
        "--idempotency-key",
        "soon",
        "--expires-in",
        "1",
    ];
    let first = call(&expiring);
    std::thread::sleep(std::time::Duration::from_secs(2));
    let retried = call(&expiring);
    assert_eq!(retried["requestId"], first["requestId"]);
    assert_eq!(retried["replayed"], true);

    let fifo = root.join("proof.fifo");
    assert!(Command::new("mkfifo")
        .arg(&fifo)
        .status()
        .unwrap()
        .success());
    let pipe = fifo.clone();
    std::thread::spawn(move || {
        for bytes in [&b"hashed"[..], &b"swapped"[..]] {
            fs::OpenOptions::new()
                .write(true)
                .open(&pipe)
                .unwrap()
                .write_all(bytes)
                .unwrap();
            std::thread::sleep(std::time::Duration::from_secs(1));
        }
    });
    let attached = call(&[
        "ask",
        "--thread-url",
        LINK,
        "-p",
        "demo",
        "--question",
        "Proof?",
        "--attach",
        fifo.to_str().unwrap(),
    ]);
    assert_eq!(
        attached["request"]["evidence"]["attachments"][0]["availability"]["digest"],
        format!("sha256:{}", hex::encode(sha2::Sha256::digest(b"hashed")))
    );

    let grant = json!({"explicitProject":"demo","explicitProjectConfirmed":true,
        "expiresAt":"2099-01-01T00:00:00Z","presentation":{"question":"Print?"},
        "interaction":{"kind":"permission","action":"Print","executorId":"printer",
            "batchId":"b","batchRevision":1,"batchDigest":format!("sha256:{}", "a".repeat(64)),
            "payer":"Studio","vendor":"Printer","unit":"sheet","quantity":1,
            "immutableInputs":[format!("sha256:{}", "b".repeat(64))],
            "totalCap":{"currency":"USD","amount":"1.00"},"feesIncluded":true,"maxRetries":0,
            "refusalOutcome":"Skip"}});
    fs::write(root.join("grant.json"), grant.to_string()).unwrap();
    let overridden = run(
        cli(root).args(["request-permission", "-p", "other", "--file", "grant.json"]),
        2,
    );
    assert!(overridden["message"]
        .as_str()
        .unwrap()
        .contains("--explicit-project"));
    let unlinked = run(
        cli(root).args(["request-permission", "--file", "grant.json"]),
        2,
    );
    assert_eq!(unlinked["issues"][0]["code"], "missing_conversation_link");
    call(&[
        "request-permission",
        "--file",
        "grant.json",
        "--thread-url",
        LINK,
    ]);

    let choice = call(&[
        "ask",
        "--thread-url",
        LINK,
        "-p",
        "demo",
        "--question",
        "Which?",
        "--choice",
        "a:Alpha",
        "--choice",
        "b:Beta",
    ]);
    let id = choice["requestId"].as_str().unwrap();
    let mut update = json!({"presentation":{"question":"Which?"},
        "interaction":{"kind":"artifact","whatChanged":"Chose alpha"},
        "changeSummary":"Report instead","requiredFeatures":["future"]});
    fs::write(root.join("update.json"), update.to_string()).unwrap();
    let revise = [
        "revise",
        id,
        "--expected-revision",
        "1",
        "--file",
        "update.json",
    ];
    assert_eq!(
        run(cli(root).args(revise), 2)["issues"][0]["code"],
        "unsupported_feature"
    );
    update.as_object_mut().unwrap().remove("requiredFeatures");
    fs::write(root.join("update.json"), update.to_string()).unwrap();
    let revised = call(&revise);
    assert_eq!(revised["request"]["authority"]["kind"], "informational");
    assert_eq!(revised["request"]["presentation"]["threadUrl"], LINK);

    let example = call(&["example", "single_choice"]);
    fs::write(root.join("example.json"), example.to_string()).unwrap();
    let at = example["revision"]["updatedAt"].as_str().unwrap();
    assert_eq!(
        call(&["check", "--file", "example.json", "--now", at])["projectId"],
        example["identity"]["projectId"]
    );

    let bare = root.join("bare.git");
    assert!(Command::new("git")
        .args(["init", "--quiet", "--bare"])
        .arg(&bare)
        .status()
        .unwrap()
        .success());
    let bound = run(
        cli(root)
            .current_dir(&bare)
            .args(["project", "bind", "-p", "demo", "--here"]),
        0,
    );
    assert_eq!(bound["kind"], "git_common_dir");
    assert_eq!(
        bound["value"],
        bare.canonicalize().unwrap().to_str().unwrap()
    );
    let plain = root.join("plain");
    fs::create_dir(&plain).unwrap();
    let pointed = run(
        cli(root)
            .current_dir(&plain)
            .env("GIT_DIR", &bare)
            .args(["project", "bind", "-p", "other", "--here"]),
        0,
    );
    assert_eq!(pointed["kind"], "git_common_dir");
    assert_eq!(pointed["value"], bound["value"]);
    assert_eq!(pointed["projectId"], other["projectId"]);
    task.abort();
}

#[test]
fn wait_deadline_bounds_setup_requests() {
    let dir = tempfile::tempdir().unwrap();
    let silent = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", silent.local_addr().unwrap());
    std::thread::spawn(move || {
        let held: Vec<_> = silent.incoming().collect();
        drop(held);
    });
    let start = Instant::now();
    let timeout = run(
        cli(dir.path())
            .env("MEATBOX_URL", &url)
            .env("MEATBOX_TOKEN", "token")
            .args(["wait", "req_slow", "--timeout", "1"]),
        4,
    );
    assert_eq!(timeout["code"], "timeout");
    assert!(start.elapsed() < std::time::Duration::from_secs(10));
}

#[test]
fn check_rejects_invalid_idempotency_key() {
    let dir = tempfile::tempdir().unwrap();
    fs::write(
        dir.path().join("request.json"),
        r#"{"project":"demo","idempotencyKey":5,"presentation":{"question":"Which?"},
            "interaction":{"kind":"response"}}"#,
    )
    .unwrap();
    assert_eq!(
        run(cli(dir.path()).args(["check", "--file", "request.json"]), 2)["issues"][0]["code"],
        "invalid_idempotency_key"
    );
}

#[cfg(target_os = "linux")]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn non_utf8_workspace() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    run(cli(root).args(["project", "create", "demo"]), 0);
    let workspace = root.join(OsString::from_vec(vec![b'w', 0xff]));
    fs::create_dir(&workspace).unwrap();
    fs::write(workspace.join("proof.txt"), "abc").unwrap();
    for args in [
        &["context"][..],
        &["ask", "--question", "Which?", "--attach", "proof.txt"],
    ] {
        let output = cli(root)
            .current_dir(&workspace)
            .args(args)
            .output()
            .unwrap();
        assert!(matches!(output.status.code(), Some(1 | 2)), "{args:?}");
        let error: Value = serde_json::from_slice(&output.stderr).unwrap();
        assert!(error["code"].is_string(), "{args:?}");
    }
    let asked = cli(root)
        .current_dir(&workspace)
        .args(["ask", "--question", "Which?"])
        .output()
        .unwrap();
    assert_ne!(asked.status.code(), Some(101));
    let printed = if asked.status.success() {
        asked.stdout
    } else {
        asked.stderr
    };
    serde_json::from_slice::<Value>(&printed).unwrap();
    task.abort();
}

fn grant_args<'a>(digest: &'a str, extra: &[&'a str]) -> Vec<&'a str> {
    let mut args = vec![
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
        "sheet",
        "--quantity",
        "1",
        "--refusal-outcome",
        "Skip",
        "--input-digest",
        digest,
        "--total-cap",
        "USD:6.00",
        "--batch-digest",
        digest,
        "--executor",
        "x",
        "--batch-revision",
        "1",
    ];
    args.extend(extra);
    args
}

#[test]
fn grant_requires_executor_and_batch_revision() {
    let dir = tempfile::tempdir().unwrap();
    let digest = format!("sha256:{}", "a".repeat(64));
    let mut args = grant_args(
        &digest,
        &["--batch-id", "b", "--expires-at", "2099-01-01T00:00:00Z"],
    );
    let executor = args.iter().position(|a| *a == "--executor").unwrap();
    args.drain(executor..executor + 4);
    let error = run(cli(dir.path()).args(args), 2);
    assert_eq!(error["code"], "invalid_args");
    let message = error["message"].as_str().unwrap();
    assert!(message.contains("--executor"), "{message}");
    assert!(message.contains("--batch-revision"), "{message}");
}

#[test]
fn grant_requires_batch_id() {
    let dir = tempfile::tempdir().unwrap();
    let digest = format!("sha256:{}", "a".repeat(64));
    let args = grant_args(&digest, &["--expires-at", "2099-01-01T00:00:00Z"]);
    let error = run(cli(dir.path()).args(args), 2);
    assert_eq!(error["code"], "invalid_args");
    assert!(error["message"].as_str().unwrap().contains("--batch-id"));
}

#[test]
fn grant_rejects_expires_in() {
    let dir = tempfile::tempdir().unwrap();
    let digest = format!("sha256:{}", "a".repeat(64));
    let args = grant_args(&digest, &["--batch-id", "b", "--expires-in", "600"]);
    let error = run(cli(dir.path()).args(args), 2);
    assert_eq!(error["code"], "invalid_args");
    assert!(error["message"].as_str().unwrap().contains("--expires-at"));
    let args = grant_args(&digest, &["--batch-id", "b"]);
    let error = run(cli(dir.path()).args(args), 2);
    assert!(error["message"].as_str().unwrap().contains("--expires-at"));
}

#[test]
fn wait_rejects_overflowing_timeout() {
    let dir = tempfile::tempdir().unwrap();
    let error = run(
        cli(dir.path()).args(["wait", "req", "--timeout", &u64::MAX.to_string()]),
        2,
    );
    assert_eq!(error["code"], "invalid_args");
}

fn env_cli(state: &Path, url: &str, token: &str) -> Command {
    let mut cmd = cli(state);
    cmd.env("MEATBOX_URL", url).env("MEATBOX_TOKEN", token);
    cmd
}

const TASK_URL: &str = "http://127.0.0.1:1/v1/hooks/0123456789abcdef/task/test";

fn install_t3(url: &str, token: &str, project: &Value) {
    ureq::post(format!("{url}/v1/t3/installations"))
        .header("Authorization", format!("Bearer {token}"))
        .header("x-meatbox-schema-version", "1")
        .send_json(json!({"environmentId":"test","projects":{"project":project["projectId"]}}))
        .unwrap();
}

async fn relay() -> (String, tokio::sync::mpsc::Receiver<Value>) {
    let (tx, rx) = tokio::sync::mpsc::channel(1);
    let path = "/v1/hooks/0123456789abcdef/task/test";
    let app = axum::Router::new().route(
        path,
        axum::routing::post(move |axum::Json(body): axum::Json<Value>| async move {
            tx.send(body).await.unwrap();
            axum::http::StatusCode::ACCEPTED
        }),
    );
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}{path}", listener.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (url, rx)
}

fn t3_cli(state: &Path, thread: &str) -> Command {
    let mut cmd = cli(state);
    cmd.env("T3CODE_THREAD_ID", thread)
        .env("T3CODE_PROJECT_ID", "project")
        .env("T3CODE_ENVIRONMENT_ID", "test");
    cmd
}

fn permission_record(project_id: &Value) -> Value {
    let dir = tempfile::tempdir().unwrap();
    let mut record = run(cli(dir.path()).args(["example", "permission"]), 0);
    record["identity"]["projectId"] = project_id.clone();
    record["revision"]["expiresAt"] = json!("2099-01-01T00:00:00Z");
    record["evidence"]["attachments"] = json!([]);
    record
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn grant_confirmation_binds_to_named_project() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    let demo = run(cli(root).args(["project", "create", "demo"]), 0);
    run(cli(root).args(["project", "create", "other"]), 0);
    run(cli(root).arg("context"), 0);
    let mut manifest = permission_record(&demo["projectId"]);
    for key in [
        "identity",
        "revision",
        "authority",
        "returnRoute",
        "schemaVersion",
    ] {
        manifest.as_object_mut().unwrap().remove(key);
    }
    manifest["explicitProjectConfirmed"] = json!(true);
    manifest["expiresAt"] = json!("2099-01-01T00:00:00Z");
    fs::write(root.join("unbound.json"), manifest.to_string()).unwrap();
    let checked = run(
        cli(root).args(["check", "-p", "other", "--file", "unbound.json"]),
        2,
    );
    assert_eq!(checked["issues"][0]["code"], "project_not_confirmed");
    let full = permission_record(&demo["projectId"]);
    fs::write(root.join("full.json"), full.to_string()).unwrap();
    let overridden = run(
        cli(root).args(["request-permission", "-p", "other", "--file", "full.json"]),
        2,
    );
    assert!(overridden["message"]
        .as_str()
        .unwrap()
        .contains("--explicit-project"));
    let granted = run(
        cli(root).args(["request-permission", "--file", "full.json"]),
        0,
    );
    assert_eq!(
        granted["request"]["identity"]["projectId"],
        demo["projectId"]
    );
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn unsupported_schema_version_is_rejected() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    run(cli(root).args(["project", "create", "demo"]), 0);
    let mut record = run(cli(root).args(["example", "single_choice"]), 0);
    record["schemaVersion"] = json!(2);
    fs::write(root.join("future.json"), record.to_string()).unwrap();
    run(
        cli(root).args(["ask", "-p", "demo", "--file", "future.json"]),
        2,
    );
    let asked = run(
        cli(root).args([
            "ask",
            "--thread-url",
            LINK,
            "-p",
            "demo",
            "--question",
            "Which?",
        ]),
        0,
    );
    let id = asked["requestId"].as_str().unwrap();
    let update = json!({"schemaVersion":2,"presentation":{"question":"Which now?"},
        "interaction":{"kind":"response"},"changeSummary":"Reworded"});
    fs::write(root.join("update.json"), update.to_string()).unwrap();
    run(
        cli(root).args([
            "revise",
            id,
            "--expected-revision",
            "1",
            "--file",
            "update.json",
        ]),
        2,
    );
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn check_full_record_skips_t3_discovery() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    let record = run(cli(root).args(["example", "single_choice"]), 0);
    fs::write(root.join("full.json"), record.to_string()).unwrap();
    let at = record["revision"]["updatedAt"].as_str().unwrap();
    let checked = run(
        cli(root).env("T3CODE_THREAD_ID", "thread").args([
            "check",
            "--file",
            "full.json",
            "--now",
            at,
        ]),
        0,
    );
    assert_eq!(checked["pass"], true);
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn rejected_submission_returns_its_key_and_frees_it() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    run(cli(root).args(["project", "create", "demo"]), 0);
    let issued = run(
        cli(root).args(["token", "create", "--operation", "artifact"]),
        0,
    );
    let limited = issued["token"].as_str().unwrap();
    let refused = run(
        env_cli(root, &url, limited).args([
            "ask",
            "--thread-url",
            LINK,
            "-p",
            "demo",
            "--question",
            "Which?",
        ]),
        5,
    );
    let key = refused["idempotencyKey"].as_str().unwrap();
    let attempts = fs::read_dir(root.join("accounts"))
        .unwrap()
        .map(|account| account.unwrap().path().join("attempts"))
        .filter(|dir| dir.exists())
        .flat_map(|dir| fs::read_dir(dir).unwrap())
        .flat_map(|credential| fs::read_dir(credential.unwrap().path()).unwrap())
        .count();
    assert_eq!(attempts, 0);
    let ready = [
        "ready",
        "-p",
        "demo",
        "--title",
        "Report",
        "--idempotency-key",
        key,
        "--expires-in",
        "600",
    ];
    let first = run(env_cli(root, &url, limited).args(ready), 0);
    let retried = run(env_cli(root, &url, limited).args(ready), 0);
    assert_eq!(retried["requestId"], first["requestId"]);
    assert_eq!(retried["replayed"], true);
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn credentials_keep_separate_owners_and_attempts() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    run(cli(root).args(["project", "create", "demo"]), 0);
    let first = run(cli(root).arg("context"), 0)["conversationId"].clone();
    let offer = run(cli(root).args(["pair", "create"]), 0);
    run(
        cli(root).args(["join", offer["pairingUri"].as_str().unwrap()]),
        0,
    );
    let rejoined = run(cli(root).arg("context"), 0)["conversationId"].clone();
    assert_ne!(rejoined, first);
    let issued = run(
        cli(root).args(["token", "create", "--operation", "artifact"]),
        0,
    );
    let limited = issued["token"].as_str().unwrap();
    let shared = [
        "ask",
        "--thread-url",
        LINK,
        "-p",
        "demo",
        "--owner",
        "shared",
        "--conversation",
        "shared",
        "--question",
        "Which?",
        "--idempotency-key",
        "shared",
        "--expires-in",
        "600",
    ];
    let asked = run(cli(root).args(shared), 0);
    run(env_cli(root, &url, limited).args(shared), 5);
    let retried = run(cli(root).args(shared), 0);
    assert_eq!(retried["requestId"], asked["requestId"]);
    assert_eq!(retried["replayed"], true);
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn changed_intent_is_not_replayed() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    run(cli(root).args(["project", "create", "demo"]), 0);
    let ask = [
        "ask",
        "--thread-url",
        LINK,
        "-p",
        "demo",
        "--question",
        "Which?",
    ];
    let keyed = |key: &'static str, extra: &[&'static str]| {
        let mut args = ask.to_vec();
        args.extend(["--idempotency-key", key]);
        args.extend(extra);
        args
    };
    run(cli(root).args(keyed("stage", &[])), 0);
    let staged = run(cli(root).args(keyed("stage", &["--staged"])), 3);
    assert_eq!(staged["code"], "idempotency_key_conflict");
    run(cli(root).args(keyed("expiry", &["--expires-in", "600"])), 0);
    let longer = run(cli(root).args(keyed("expiry", &["--expires-in", "60"])), 3);
    assert_eq!(longer["code"], "idempotency_key_conflict");
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn replay_skips_project_resolution() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    run(cli(root).args(["project", "create", "demo"]), 0);
    let ask = [
        "ask",
        "--thread-url",
        LINK,
        "--question",
        "Which?",
        "--idempotency-key",
        "sole",
    ];
    let first = run(cli(root).args(ask), 0);
    run(cli(root).args(["project", "create", "other"]), 0);
    let retried = run(cli(root).args(ask), 0);
    assert_eq!(retried["requestId"], first["requestId"]);
    assert_eq!(retried["replayed"], true);
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn explicit_transport_switches_saved_route() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    run(cli(root).args(["project", "create", "demo"]), 0);
    let ask = |question: &'static str, extra: &[&'static str]| {
        let mut args = vec![
            "ask",
            "--thread-url",
            LINK,
            "-p",
            "demo",
            "--conversation",
            "switch",
            "--question",
            question,
        ];
        args.extend(extra);
        run(cli(root).args(args), 0)
    };
    let listened = ask("Listen?", &[]);
    assert_eq!(
        listened["request"]["returnRoute"]["transport"],
        "outboundConsumer"
    );
    let polled = ask("Poll?", &["--poll"]);
    assert_eq!(polled["request"]["returnRoute"]["transport"], "pollOnly");
    let hooked = ask("Hook?", &["--webhook-url", "http://127.0.0.1:1/switch"]);
    assert_eq!(hooked["request"]["returnRoute"]["transport"], "webhook");
    let repolled = ask("Poll again?", &["--poll"]);
    assert_eq!(repolled["request"]["returnRoute"]["transport"], "pollOnly");
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn publish_webhook_keeps_t3_transport() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    let project = run(cli(root).args(["project", "create", "demo"]), 0);
    install_t3(&url, &token, &project);
    let first = staged(t3_cli(root, "x").args(["ask", "--question", "Ship?"]));
    let id = first["requestId"].as_str().unwrap();
    let hook = TASK_URL;
    run(
        t3_cli(root, "x").args([
            "connect",
            "t3",
            "--webhook-url",
            hook,
            "--scheduled-task-id",
            "task",
            "--publish",
            id,
            "--revision",
            "1",
        ]),
        0,
    );
    let later = run(
        t3_cli(root, "x").args(["ask", "--staged", "--question", "Later?"]),
        0,
    );
    assert_eq!(later["request"]["returnRoute"]["transport"], "webhook");
    let id = later["requestId"].as_str().unwrap();
    let replacement = "http://127.0.0.1:1/v1/hooks/0123456789abcdef/task/other";
    run(
        t3_cli(root, "x").args([
            "publish",
            id,
            "--revision",
            "1",
            "--webhook-url",
            replacement,
        ]),
        2,
    );
    let published = run(
        t3_cli(root, "x").args(["publish", id, "--revision", "1", "--webhook-url", hook]),
        0,
    );
    assert_eq!(published["state"], "open");
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn t3_publisher_without_route_permission() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    let project = run(cli(root).args(["project", "create", "demo"]), 0);
    install_t3(&url, &token, &project);
    let issued = run(cli(root).args(["token", "create"]), 0);
    let publisher = issued["token"].as_str().unwrap();
    fs::create_dir(root.join("publisher")).unwrap();
    let as_publisher = || {
        let mut cmd = t3_cli(&root.join("publisher"), "p");
        cmd.env("MEATBOX_URL", &url).env("MEATBOX_TOKEN", publisher);
        cmd
    };
    let stage = staged(as_publisher().args(["ask", "--question", "Ship?"]));
    let next = stage["nextAction"].as_str().unwrap();
    assert!(next.contains("lacks route permission"), "{next}");
    assert!(next.contains("account owner"), "{next}");
    assert!(next.contains("--challenge"), "{next}");
    let id = stage["requestId"].as_str().unwrap();
    assert_eq!(
        stage["setup"]["argv"],
        json!(["meatbox", "publish", id, "--revision", "1"])
    );
    let held = staged(as_publisher().args(["ask", "--staged", "--question", "Hold?"]));
    assert_eq!(held["setup"]["argv"][1], "publish");
    let (hook, mut wakes) = relay().await;
    let args = stage["setup"]["ownerArgv"]
        .as_array()
        .unwrap()
        .iter()
        .skip(1)
        .map(|arg| match arg.as_str().unwrap() {
            "<url>" => hook.as_str(),
            "<task>" => "task",
            other => other,
        })
        .collect::<Vec<_>>();
    assert_eq!(run(as_publisher().args(&args), 5)["status"], 403);
    let bound = run(t3_cli(root, "p").args(&args), 0);
    assert_eq!(bound["state"], "staged");
    assert_eq!(
        bound["request"]["authority"]["publisherId"],
        issued["credentialId"]
    );
    assert_eq!(
        run(cli(root).args(["publish", id, "--revision", "1"]), 5)["status"],
        403
    );
    let published = run(as_publisher().args(["publish", id, "--revision", "1"]), 0);
    assert_eq!(published["state"], "open");
    let later = run(as_publisher().args(["ask", "--question", "Again?"]), 0);
    assert_eq!(later["state"], "open");
    let answer = run(cli(root).args(["answer", id, "--text", "yes"]), 0);
    let wake = tokio::time::timeout(std::time::Duration::from_secs(5), wakes.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(wake["eventId"], answer["event"]["eventId"]);
    let fetched = run(
        as_publisher().args(["get", wake["requestId"].as_str().unwrap()]),
        0,
    );
    assert_eq!(fetched["outcome"]["submission"]["answer"]["text"], "yes");
    let ack = run(
        as_publisher().args(["ack", wake["eventId"].as_str().unwrap()]),
        0,
    );
    assert_eq!(ack["delivery"], "acknowledged");
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn historical_t3_url_requires_a_current_binding_before_delivery() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    let account = join(root, &url, &token);
    let project = run(cli(root).args(["project", "create", "demo"]), 0);
    install_t3(&url, &token, &project);
    let (hook, mut wakes) = relay().await;
    let thread = || t3_cli(root, "legacy");
    run(thread().args(["connect", "t3", "--webhook-url", &hook]), 0);
    let account_id = account["accountId"].as_str().unwrap();
    let state = root
        .join("accounts")
        .join(hex::encode(sha2::Sha256::digest(account_id)));
    let routes = state.join("routes.json");
    let mut history: Value = serde_json::from_slice(&fs::read(&routes).unwrap()).unwrap();
    assert_eq!(history["routes"][0]["route"]["transport"], "webhook");
    history["routes"][0]["route"]["transport"] = json!("t3Thread");
    fs::write(routes, history.to_string()).unwrap();
    let manifest = json!({"presentation":{"question":"Ship?"},"interaction":{"kind":"response"}});
    fs::write(root.join("ask.json"), manifest.to_string()).unwrap();
    let check = || run(thread().args(["check", "--file", "ask.json"]), 0)["routeReady"].clone();
    assert_eq!(check(), false);
    let ask = ["ask", "--file", "ask.json"];
    let pending = staged(thread().args(ask));
    assert_eq!(pending["state"], "staged");
    assert!(!pending.to_string().contains(&hook));
    let id = pending["requestId"].as_str().unwrap();
    assert_eq!(
        run(thread().args(["publish", id, "--revision", "1"]), 3)["code"],
        "t3_setup_required"
    );
    assert_eq!(
        run(
            t3_cli(root, "other").args(["connect", "t3", "--webhook-url", &hook]),
            3
        )["code"],
        "conflict"
    );
    let bound = run(
        thread().args([
            "connect",
            "t3",
            "--publish",
            id,
            "--revision",
            "1",
            "--scheduled-task-id",
            "task",
        ]),
        0,
    );
    assert_eq!(bound["published"], true);
    assert_eq!(check(), true);
    let wrong = run(
        thread()
            .env("T3CODE_PROJECT_ID", "other")
            .args(["check", "--file", "ask.json"]),
        0,
    );
    assert_eq!(wrong["routeReady"], false);
    assert_eq!(run(thread().args(ask), 0)["state"], "open");
    let answer = run(cli(root).args(["answer", id, "--text", "yes"]), 0);
    let wake = tokio::time::timeout(std::time::Duration::from_secs(5), wakes.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(wake["requestId"], id);
    assert_eq!(wake["eventId"], answer["event"]["eventId"]);
    let fetched = run(thread().args(["get", id]), 0);
    assert_eq!(fetched["outcome"]["eventId"], wake["eventId"]);
    let ack = run(thread().args(["ack", wake["eventId"].as_str().unwrap()]), 0);
    assert_eq!(ack["delivery"], "acknowledged");
    run(
        thread().args(["connect", "t3", "--webhook-url", TASK_URL]),
        0,
    );
    assert_eq!(check(), false);
    assert_eq!(staged(thread().args(ask))["state"], "staged");
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn t3_publish_replays_without_route_changes() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    let project = run(cli(root).args(["project", "create", "demo"]), 0);
    install_t3(&url, &token, &project);
    let connect = |thread: &str, hook: &str, id: &str| {
        let mut cmd = t3_cli(root, thread);
        cmd.args([
            "connect",
            "t3",
            "--webhook-url",
            hook,
            "--publish",
            id,
            "--revision",
            "1",
        ]);
        cmd
    };
    let first = staged(t3_cli(root, "x").args(["ask", "--question", "Ship?"]));
    let id = first["requestId"].as_str().unwrap();
    assert_eq!(
        run(
            connect("x", TASK_URL, id).args(["--scheduled-task-id", "task"]),
            0
        )["state"],
        "open"
    );
    let route = ["connect", "t3", "--webhook-url", TASK_URL];
    let before = run(t3_cli(root, "x").args(route), 0)["routeVersion"].clone();
    let moved = run(&mut connect("x", "http://127.0.0.1:1/x2", id), 0);
    assert_eq!(moved["replayed"], true);
    assert_eq!(
        run(t3_cli(root, "x").args(route), 0)["routeVersion"],
        before
    );
    let update = json!({"presentation":{"question":"Ship now?"},
        "interaction":{"kind":"response"},"changeSummary":"Reworded"});
    fs::write(root.join("update.json"), update.to_string()).unwrap();
    run(
        cli(root).args([
            "revise",
            id,
            "--expected-revision",
            "1",
            "--file",
            "update.json",
        ]),
        0,
    );
    let revised = run(&mut connect("x", TASK_URL, id), 0);
    assert_eq!(revised["replayed"], true);

    let cancelled = staged(t3_cli(root, "c").args(["ask", "--question", "Drop?"]));
    let id = cancelled["requestId"].as_str().unwrap();
    run(
        cli(root).args(["cancel", id, "--base-revision", "1", "--reason", "obsolete"]),
        0,
    );
    let refused = run(&mut connect("c", "http://127.0.0.1:1/c", id), 3);
    assert_eq!(refused["code"], "already_terminal");
    run(t3_cli(root, "c").args(["connect", "t3"]), 2);

    let expiring =
        staged(t3_cli(root, "e").args(["ask", "--question", "Soon?", "--expires-in", "1"]));
    let id = expiring["requestId"].as_str().unwrap();
    std::thread::sleep(std::time::Duration::from_secs(2));
    assert_eq!(
        run(&mut connect("e", "http://127.0.0.1:1/e", id), 3)["code"],
        "expired"
    );
    run(t3_cli(root, "e").args(["connect", "t3"]), 0);
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn context_revalidates_unknown_project() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    let saved = root.join("saved");
    let writer = root.join("writer");
    fs::create_dir_all(&writer).unwrap();
    join(&saved, &url, &token);
    run(cli(&saved).args(["project", "create", "demo"]), 0);
    run(cli(&saved).arg("context"), 0);
    let fresh = run(
        env_cli(&writer, &url, &token).args(["project", "create", "fresh"]),
        0,
    );
    let found = run(cli(&saved).args(["context", "-p", "fresh"]), 0);
    assert_eq!(found["projectId"], fresh["projectId"]);
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn bind_here_rejects_non_utf8_git_dir() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    run(cli(root).args(["project", "create", "demo"]), 0);
    let bin = root.join("bin");
    fs::create_dir(&bin).unwrap();
    let git = bin.join("git");
    fs::write(&git, "#!/bin/sh\nprintf '/tmp/\\377\\n'\n").unwrap();
    fs::set_permissions(&git, fs::Permissions::from_mode(0o755)).unwrap();
    let path = format!("{}:/bin:/usr/bin", bin.display());
    let error = run(
        cli(root)
            .env("PATH", path)
            .args(["project", "bind", "-p", "demo", "--here"]),
        2,
    );
    assert!(error["message"].as_str().unwrap().contains("UTF-8"));
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn wait_timeout_bounds_profile_lock() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    let saved = root.join("saved");
    let writer = root.join("writer");
    fs::create_dir_all(&writer).unwrap();
    let account = join(&saved, &url, &token)["accountId"]
        .as_str()
        .unwrap()
        .to_owned();
    run(cli(&saved).args(["project", "create", "demo"]), 0);
    let asked = run(
        cli(&saved).args([
            "ask",
            "--thread-url",
            LINK,
            "-p",
            "demo",
            "--question",
            "Which?",
        ]),
        0,
    );
    let id = asked["requestId"].as_str().unwrap();
    run(
        env_cli(&writer, &url, &token).args(["project", "create", "bump"]),
        0,
    );
    let lock = fs::OpenOptions::new()
        .append(true)
        .open(
            saved
                .join("accounts")
                .join(hex::encode(sha2::Sha256::digest(&account)))
                .join("profile.lock"),
        )
        .unwrap();
    lock.lock().unwrap();
    let wait = |args: &[&str]| {
        let mut child = cli(&saved)
            .args(["wait", id])
            .args(args)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let start = Instant::now();
        while child.try_wait().unwrap().is_none()
            && start.elapsed() < std::time::Duration::from_secs(10)
        {
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        let finished = child.try_wait().unwrap().is_some();
        if !finished {
            child.kill().unwrap();
        }
        let output = child.wait_with_output().unwrap();
        assert!(finished, "wait {args:?} still blocked after 10 seconds");
        output
    };
    let output = wait(&["--timeout", "1"]);
    assert_eq!(output.status.code(), Some(4));
    let stderr = String::from_utf8_lossy(&output.stderr);
    let error: Value = serde_json::from_str(stderr.lines().last().unwrap()).unwrap();
    assert_eq!(error["code"], "timeout");
    let answer = run(
        env_cli(&writer, &url, &token).args(["answer", id, "--text", "Ship"]),
        0,
    );
    let output = wait(&["--timeout", "2", "--ack"]);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert_eq!(output.status.code(), Some(0), "{stderr}");
    assert!(stderr.starts_with("warning:"), "{stderr}");
    let ack: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(ack["eventId"], answer["event"]["eventId"]);
    assert_eq!(ack["delivery"], "acknowledged");
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn replay_requires_the_same_workspace() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    let mut projects = vec![];
    for (slug, workspace) in [("demo", "a"), ("other", "b")] {
        run(cli(root).args(["project", "create", slug]), 0);
        let path = root.join(workspace);
        fs::create_dir(&path).unwrap();
        run(
            cli(root)
                .current_dir(&path)
                .args(["project", "bind", "-p", slug, "--here"]),
            0,
        );
        projects.push(path);
    }
    let ask = [
        "ask",
        "--thread-url",
        LINK,
        "--question",
        "Which?",
        "--idempotency-key",
        "where",
    ];
    run(cli(root).current_dir(&projects[0]).args(ask), 0);
    let moved = run(cli(root).current_dir(&projects[1]).args(ask), 3);
    assert_eq!(moved["code"], "idempotency_key_conflict");
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn replay_requires_the_same_t3_webhook() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    run(cli(root).args(["project", "create", "demo"]), 0);
    let ask = ["ask", "--question", "Hook?", "--idempotency-key", "hooked"];
    staged(t3_cli(root, "e").args(ask));
    let hooked = run(
        t3_cli(root, "e")
            .env("T3CODE_WEBHOOK_URL", "http://127.0.0.1:1/e")
            .args(ask),
        3,
    );
    assert_eq!(hooked["code"], "idempotency_key_conflict");
    run(t3_cli(root, "e").args(["connect", "t3"]), 2);
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn failure_after_creation_reports_the_request() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    let account = join(root, &url, &token)["accountId"]
        .as_str()
        .unwrap()
        .to_owned();
    run(cli(root).args(["project", "create", "demo"]), 0);
    run(
        cli(root).args(["ask", "--thread-url", LINK, "--question", "First?"]),
        0,
    );
    let store = root
        .join("accounts")
        .join(hex::encode(sha2::Sha256::digest(&account)));
    fs::set_permissions(&store, fs::Permissions::from_mode(0o500)).unwrap();
    if fs::write(store.join("probe"), "").is_err() {
        let output = cli(root)
            .args([
                "ask",
                "--thread-url",
                LINK,
                "--conversation",
                "fresh",
                "--question",
                "Second?",
            ])
            .args(["--idempotency-key", "late"])
            .output()
            .unwrap();
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert_eq!(output.status.code(), Some(1), "{stderr}");
        let error: Value = serde_json::from_str(stderr.lines().last().unwrap()).unwrap();
        assert_eq!(error["idempotencyKey"], "late");
        let id = error["requestId"].as_str().unwrap();
        assert!(error["hint"].as_str().unwrap().contains(id), "{error}");
    }
    fs::set_permissions(&store, fs::Permissions::from_mode(0o700)).unwrap();
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn rejected_t3_request_leaves_webhook_unclaimed() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    run(cli(root).args(["project", "create", "demo"]), 0);
    let hook = "http://127.0.0.1:1/shared";
    let ask = |thread: &str, extra: &[&str]| {
        let mut cmd = t3_cli(root, thread);
        cmd.args(["ask", "--question", "Which?", "--webhook-url", hook])
            .args(extra);
        cmd
    };
    run(&mut ask("x", &["-p", "missing"]), 2);
    assert!(!root.join("t3-webhooks.json").exists());
    assert_eq!(staged(&mut ask("y", &[]))["state"], "staged");
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn publish_webhook_requires_the_owning_thread() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    run(cli(root).args(["project", "create", "demo"]), 0);
    let route = ["connect", "t3", "--webhook-url", "http://127.0.0.1:1/x"];
    let before = run(t3_cli(root, "x").args(route), 0)["routeVersion"].clone();
    let later = staged(t3_cli(root, "x").args(["ask", "--staged", "--question", "Later?"]));
    let id = later["requestId"].as_str().unwrap();
    let foreign = run(
        t3_cli(root, "y").args([
            "publish",
            id,
            "--revision",
            "1",
            "--webhook-url",
            "http://127.0.0.1:1/y",
        ]),
        2,
    );
    assert_eq!(foreign["code"], "invalid_args");
    assert_eq!(
        run(t3_cli(root, "x").args(route), 0)["routeVersion"],
        before
    );
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn t3_thread_link_is_independent_of_the_webhook_and_route_owner() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    run(cli(root).args(["project", "create", "demo"]), 0);
    let missing = run(cli(root).args(["ask", "--question", "Ship?"]), 2);
    assert_eq!(missing["issues"][0]["code"], "missing_conversation_link");
    let hook = "http://127.0.0.1:1/thread";
    let route = "t3-thread://v2/test/task%3A1";
    for flags in [&["--poll"][..], &["--owner", "worker"]] {
        let result = run(
            t3_cli(root, "task:1")
                .args(["ask", "--question", "Ship?"])
                .args(flags),
            0,
        );
        assert_eq!(result["request"]["presentation"]["threadUrl"], route);
        assert!(result["request"]["returnRoute"]["verifiedConversationLink"].is_null());
    }
    let replay = [
        "ask",
        "--poll",
        "--question",
        "Replay?",
        "--idempotency-key",
        "same",
    ];
    let original = run(t3_cli(root, "task:1").args(replay), 0);
    let retry = run(t3_cli(root, "another").args(replay), 0);
    assert_eq!(retry["requestId"], original["requestId"]);
    assert_eq!(retry["request"]["presentation"]["threadUrl"], route);
    let ready = run(
        t3_cli(root, "task:1").args(["ready", "--poll", "--title", "Report"]),
        0,
    );
    assert_eq!(ready["request"]["presentation"]["threadUrl"], route);
    let ask = |args: &[&str]| {
        let mut cmd = t3_cli(root, "task:1");
        cmd.env("MEATBOX_T3_WEBHOOK_URL", hook)
            .args(["ask", "--harness", "t3"])
            .args(args);
        let result = staged(&mut cmd);
        assert_eq!(result["state"], "staged");
        assert!(!result.to_string().contains(hook));
        assert_eq!(
            result["request"]["returnRoute"]["verifiedConversationLink"],
            route
        );
        result["request"]["presentation"]["threadUrl"].clone()
    };
    assert_eq!(ask(&["--question", "Ship?"]), route);
    let manifest = "https://example.invalid/thread/2";
    let data = json!({"presentation":{"question":"Ship?","threadUrl":manifest},
        "interaction":{"kind":"response"}});
    fs::write(root.join("request.json"), data.to_string()).unwrap();
    assert_eq!(ask(&["--file", "request.json"]), manifest);
    let origin = "t3-thread://v2/test/original";
    assert_eq!(
        ask(&[
            "--file",
            "request.json",
            "--thread-url",
            origin,
            "--t3-webhook-url",
            hook
        ]),
        origin
    );
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn long_t3_routes_stage_without_a_derived_thread_link() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    run(cli(root).args(["project", "create", "demo"]), 0);
    let thread = "t:".repeat(700);
    let manifest = json!({"presentation":{"question":"Ship?"},"interaction":{"kind":"response"}});
    run(cli(root).arg("context"), 0);
    let check = ["check", "--file", "request.json"];
    let offline = tempfile::tempdir().unwrap();
    for dir in [root, offline.path()] {
        fs::write(dir.join("request.json"), manifest.to_string()).unwrap();
        run(cli(dir).args(check), 0);
        run(cli(dir).args(check).args(["--thread-url", LINK]), 0);
        run(t3_cli(dir, &thread).args(check), 0);
    }
    let route = format!("t3-thread://v2/test/{}", "t%3A".repeat(700));
    let ask = |args: &[&str]| {
        let mut cmd = t3_cli(root, &thread);
        cmd.env("MEATBOX_T3_WEBHOOK_URL", "http://127.0.0.1:1/long")
            .args(["ask", "--harness", "t3", "--question", "Ship?"])
            .args(args);
        let result = staged(&mut cmd);
        assert_eq!(result["state"], "staged");
        assert_eq!(
            result["request"]["returnRoute"]["verifiedConversationLink"],
            route
        );
        result["request"]["presentation"]["threadUrl"].clone()
    };
    assert_eq!(ask(&[]), Value::Null);
    let origin = "https://example.invalid/thread/long";
    assert_eq!(ask(&["--thread-url", origin]), origin);
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn retry_ignores_a_shadowed_t3_webhook_environment_value() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    run(cli(root).args(["project", "create", "demo"]), 0);
    let ask = |shadowed: &str| {
        let mut cmd = t3_cli(root, "retry");
        cmd.env("MEATBOX_T3_WEBHOOK_URL", shadowed)
            .args(["ask", "--harness", "t3", "--question", "Ship?"])
            .args(["--idempotency-key", "shadowed", "--expires-in", "600"])
            .args(["--t3-webhook-url", "http://127.0.0.1:1/flag"]);
        staged(&mut cmd)
    };
    let first = ask("http://127.0.0.1:1/before");
    let retried = ask("http://127.0.0.1:1/after");
    assert_eq!(retried["requestId"], first["requestId"]);
    assert_eq!(retried["replayed"], true);
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn t3_ask_retry_keeps_the_verified_webhook() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    let project = run(cli(root).args(["project", "create", "demo"]), 0);
    install_t3(&url, &token, &project);
    let (hook, mut wakes) = relay().await;
    let ask = || {
        let mut cmd = t3_cli(root, "x");
        cmd.env("T3CODE_WEBHOOK_URL", TASK_URL).args([
            "ask",
            "--question",
            "Ship?",
            "--idempotency-key",
            "retry",
        ]);
        cmd
    };
    let first = staged(&mut ask());
    let id = first["requestId"].as_str().unwrap();
    let bound = run(
        t3_cli(root, "x").args([
            "connect",
            "t3",
            "--publish",
            id,
            "--revision",
            "1",
            "--scheduled-task-id",
            "task",
            "--webhook-url",
            &hook,
        ]),
        0,
    );
    assert_eq!(bound["state"], "open");
    let retried = run(&mut ask(), 0);
    assert_eq!(retried["replayed"], true);
    let answer = run(cli(root).args(["answer", id, "--text", "yes"]), 0);
    let wake = tokio::time::timeout(std::time::Duration::from_secs(5), wakes.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(wake["eventId"], answer["event"]["eventId"]);
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn t3_check_is_not_ready_for_a_replacement_webhook() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    let project = run(cli(root).args(["project", "create", "demo"]), 0);
    install_t3(&url, &token, &project);
    let first = staged(t3_cli(root, "x").args(["ask", "--question", "Ship?"]));
    let id = first["requestId"].as_str().unwrap();
    run(
        t3_cli(root, "x").args([
            "connect",
            "t3",
            "--publish",
            id,
            "--revision",
            "1",
            "--scheduled-task-id",
            "task",
            "--webhook-url",
            TASK_URL,
        ]),
        0,
    );
    let manifest = json!({"presentation":{"question":"Ship?"},"interaction":{"kind":"response"}});
    fs::write(root.join("ask.json"), manifest.to_string()).unwrap();
    let check = |hook: &str| {
        run(
            t3_cli(root, "x")
                .env("T3CODE_WEBHOOK_URL", hook)
                .args(["check", "--file", "ask.json"]),
            0,
        )["routeReady"]
            .clone()
    };
    assert_eq!(check(TASK_URL), true);
    assert_eq!(
        check("http://127.0.0.1:2/v1/hooks/0123456789abcdef/task/test"),
        false
    );
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn t3_connect_replay_survives_a_later_route_change() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    let project = run(cli(root).args(["project", "create", "demo"]), 0);
    install_t3(&url, &token, &project);
    let first = staged(t3_cli(root, "x").args(["ask", "--question", "Ship?"]));
    let id = first["requestId"].as_str().unwrap();
    let connect = [
        "connect",
        "t3",
        "--publish",
        id,
        "--revision",
        "1",
        "--scheduled-task-id",
        "task",
        "--webhook-url",
        TASK_URL,
    ];
    assert_eq!(run(t3_cli(root, "x").args(connect), 0)["state"], "open");
    run(
        t3_cli(root, "x").args(["connect", "t3", "--webhook-url", "http://127.0.0.1:1/later"]),
        0,
    );
    assert_eq!(run(t3_cli(root, "x").args(connect), 0)["replayed"], true);
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn t3_ask_replay_reports_the_live_request() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    let project = run(cli(root).args(["project", "create", "demo"]), 0);
    install_t3(&url, &token, &project);
    let ask = || {
        let mut cmd = t3_cli(root, "x");
        cmd.args(["ask", "--question", "Ship?", "--idempotency-key", "live"]);
        cmd
    };
    let first = staged(&mut ask());
    let id = first["requestId"].as_str().unwrap();
    let update = json!({"presentation":{"question":"Ship now?"},
        "interaction":{"kind":"response"},"changeSummary":"Reworded"});
    fs::write(root.join("update.json"), update.to_string()).unwrap();
    run(
        cli(root).args([
            "revise",
            id,
            "--expected-revision",
            "1",
            "--file",
            "update.json",
        ]),
        0,
    );
    let revised = staged(&mut ask());
    assert_eq!(revised["revision"], 2);
    assert_eq!(revised["state"], "staged");
    assert_eq!(revised["setup"]["argv"][6], "2");
    run(
        t3_cli(root, "x").args([
            "connect",
            "t3",
            "--publish",
            id,
            "--revision",
            "2",
            "--scheduled-task-id",
            "task",
            "--webhook-url",
            TASK_URL,
        ]),
        0,
    );
    run(cli(root).args(["answer", id, "--text", "yes"]), 0);
    let answered = run(&mut ask(), 0);
    assert_eq!(answered["state"], "answered", "{answered}");
    assert_eq!(answered["published"], true);
    assert!(answered.get("setup").is_none());
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn t3_ask_replaces_the_webhook() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    run(cli(root).args(["project", "create", "demo"]), 0);
    let ask = |hook: &str| {
        let mut cmd = t3_cli(root, "x");
        cmd.args(["ask", "--question", "Which?", "--webhook-url", hook]);
        staged(&mut cmd)
    };
    assert_eq!(
        ask("http://127.0.0.1:1/a")["request"]["returnRoute"]["routeRevision"],
        1
    );
    let moved = ask("http://127.0.0.1:1/b");
    assert_eq!(moved["request"]["returnRoute"]["routeRevision"], 2);
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn owner_setup_uses_request_id_instead_of_shell_conversation_text() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    run(cli(root).args(["project", "create", "demo"]), 0);
    let issued = run(cli(root).args(["token", "create"]), 0);
    let cid = "conv'$(id);echo";
    let stage = staged(
        t3_cli(root, "q")
            .env("MEATBOX_URL", &url)
            .env("MEATBOX_TOKEN", issued["token"].as_str().unwrap())
            .args(["ask", "--conversation", cid, "--question", "Ship?"]),
    );
    assert_eq!(stage["setup"]["ownerArgv"][4], stage["requestId"]);
    assert!(!stage["nextAction"].as_str().unwrap().contains(cid));
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn t3_environment_webhook_replaces_the_route() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    run(cli(root).args(["project", "create", "demo"]), 0);
    let ask = |hook: &str| {
        let mut cmd = t3_cli(root, "x");
        cmd.env("T3CODE_WEBHOOK_URL", hook)
            .args(["ask", "--question", "Which?"]);
        staged(&mut cmd)
    };
    let first = ask("http://127.0.0.1:1/a");
    assert_eq!(first["request"]["returnRoute"]["routeRevision"], 1);
    let same = ask("http://127.0.0.1:1/a");
    assert_eq!(same["request"]["returnRoute"]["routeRevision"], 1);
    let moved = ask("http://127.0.0.1:1/b");
    assert_eq!(moved["request"]["returnRoute"]["routeRevision"], 2);
    assert_eq!(moved["request"]["returnRoute"]["transport"], "webhook");
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn revise_keeps_confirmation_for_a_replacement_grant() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    let demo = run(cli(root).args(["project", "create", "demo"]), 0);
    let asked = run(
        cli(root).args([
            "ask",
            "--thread-url",
            LINK,
            "-p",
            "demo",
            "--question",
            "Which?",
        ]),
        0,
    );
    assert_eq!(
        asked["request"]["authority"]["explicitProjectConfirmed"],
        false
    );
    let id = asked["requestId"].as_str().unwrap();
    let mut grant = permission_record(&demo["projectId"]);
    for key in ["identity", "revision", "authority", "returnRoute"] {
        grant.as_object_mut().unwrap().remove(key);
    }
    grant["explicitProjectConfirmed"] = json!(true);
    grant["expiresAt"] = json!("2099-01-01T00:00:00Z");
    grant["changeSummary"] = json!("Now a grant");
    fs::write(root.join("grant.json"), grant.to_string()).unwrap();
    let revised = run(
        cli(root).args([
            "revise",
            id,
            "--expected-revision",
            "1",
            "--file",
            "grant.json",
        ]),
        0,
    );
    let fetched = run(cli(root).args(["get", id]), 0);
    assert_eq!(
        fetched["request"]["authority"]["kind"], "explicitGrant",
        "{revised}"
    );
    assert_eq!(
        fetched["request"]["authority"]["explicitProjectConfirmed"],
        true
    );
    task.abort();
}

#[test]
fn check_rejects_invalid_standalone_owner() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let mut manifest = run(cli(root).args(["example", "single_choice"]), 0);
    for key in ["identity", "revision", "authority", "returnRoute"] {
        manifest.as_object_mut().unwrap().remove(key);
    }
    manifest["standaloneOwnerId"] = json!("bad owner");
    fs::write(root.join("owner.json"), manifest.to_string()).unwrap();
    let checked = run(
        cli(root).args(["check", "-p", "demo", "--file", "owner.json"]),
        2,
    );
    assert_eq!(checked["pass"], false);
    assert_eq!(checked["issues"][0]["path"], "/standaloneOwnerId");
}

#[test]
fn check_rejects_invalid_t3_webhook() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let mut manifest = run(cli(root).args(["example", "single_choice"]), 0);
    for key in ["identity", "revision", "authority", "returnRoute"] {
        manifest.as_object_mut().unwrap().remove(key);
    }
    fs::write(root.join("hook.json"), manifest.to_string()).unwrap();
    let check = |hook: &str, code: i32| {
        run(
            t3_cli(root, "x").env("T3CODE_WEBHOOK_URL", hook).args([
                "check",
                "-p",
                "demo",
                "--file",
                "hook.json",
            ]),
            code,
        )
    };
    let checked = check("not-a-url", 2);
    assert_eq!(checked["pass"], false);
    assert_eq!(checked["issues"][0]["path"], "/returnRoute/webhookUrl");
    assert_eq!(check("http://127.0.0.1:1/x", 0)["routeReady"], false);
}

const WORKFLOW_CREDENTIAL: &str = "cred_AAAAAAAAAAAAAAAAAAAAAA";
const WORKFLOW_LINK: &str = "t3-thread://v2/env-demo/lane-demo";

fn enroll_workflow_publisher(root: &Path, url: &str, token: &str, account: &str) -> String {
    let project = run(cli(root).args(["project", "create", "demo"]), 0);
    let proposed = WORKFLOW_CREDENTIAL;
    let publisher = format!("mbx_publisher_{proposed}.{}", "A".repeat(43));
    let hash = |s: &str| hex::encode(sha2::Sha256::digest(s));
    let pending:Value=ureq::post(format!("{url}/v1/pair/requests")).send_json(json!({
        "proposedCredentialId":proposed,"deviceName":"workflow","purpose":"workflow_publisher",
        "environmentId":"env-demo","proposedTokenHash":hash(&publisher),"pollSecretHash":hash("proof")
    })).unwrap().body_mut().read_json().unwrap();
    let path = format!(
        "{url}/v1/pair/requests/{}",
        pending["requestId"].as_str().unwrap()
    );
    ureq::post(format!("{path}/decision"))
        .header("x-meatbox-schema-version", "1")
        .header("authorization", format!("Bearer {token}"))
        .send_json(json!({"approve":true,"code":pending["code"],
        "approvedProjectIds":[project["projectId"]]}))
        .unwrap();
    ureq::post(format!("{path}/status"))
        .send_json(json!({"pollSecret":"proof","proposedToken":publisher}))
        .unwrap();
    let profile = root
        .join("accounts")
        .join(hash(account))
        .join("profile.json");
    let mut saved: Value = serde_json::from_slice(&fs::read(&profile).unwrap()).unwrap();
    saved["credentialKind"] = json!("publisher");
    saved["credentialId"] = json!(proposed);
    saved["token"] = json!(publisher);
    saved["manages"] = json!(false);
    saved["stale"] = json!(true);
    fs::write(profile, saved.to_string()).unwrap();
    publisher
}

fn workflow_ask(root: &Path, wait: &str) -> Command {
    let mut cmd = cli(root);
    cmd.args([
        "ask",
        "--question",
        "Ship?",
        "--harness",
        "t3-workflow",
        "--wait-schema",
        "requestId,eventId",
        "--run-id",
        "run-demo",
        "--wait-name",
        wait,
        "--environment-id",
        "env-demo",
        "--thread-url",
        WORKFLOW_LINK,
        "--idempotency-key",
        "run-demo/decision/release",
    ]);
    cmd
}

fn fake_t3(root: &Path, script: &str) {
    fs::create_dir_all(root.join("userdata")).unwrap();
    fs::write(root.join("userdata/environment-id"), "env-demo").unwrap();
    let path = root.join("t3");
    fs::write(&path, script).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn workflow_listener_skips_a_corrected_answer() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let service = Service::open(
        root.join("server"),
        url.clone(),
        true,
        Webhooks::AllowPrivate,
    )
    .await
    .unwrap();
    let token = service.bootstrap_token.clone().unwrap();
    let pending = std::sync::Arc::new(std::sync::Mutex::new(None::<String>));
    let slot = pending.clone();
    let (base, owner) = (url.clone(), token.clone());
    let correcting = axum::middleware::from_fn(
        move |request: axum::extract::Request, next: axum::middleware::Next| {
            let (slot, base, owner) = (slot.clone(), base.clone(), owner.clone());
            async move {
                let pull = request.uri().path() == "/v1/events/pull";
                let response = next.run(request).await;
                if !pull {
                    return response;
                }
                let (parts, body) = response.into_parts();
                let bytes = axum::body::to_bytes(body, usize::MAX).await.unwrap();
                let data: Value = serde_json::from_slice(&bytes).unwrap();
                let rid = slot.lock().unwrap().take();
                if let (Some(rid), Some(event)) = (rid, data["events"][0]["eventId"].as_str()) {
                    let body = json!({"supersedesEventId":event,"submission":{
                        "requestId":rid,"baseRevision":1,"idempotencyKey":"correction",
                        "answer":{"kind":"response","text":"Hold","wrapUp":false}}});
                    tokio::task::spawn_blocking(move || {
                        ureq::post(format!("{base}/v1/requests/{rid}/correct"))
                            .header("x-meatbox-schema-version", "1")
                            .header("authorization", format!("Bearer {owner}"))
                            .send_json(body)
                            .unwrap();
                    })
                    .await
                    .unwrap();
                }
                axum::response::Response::from_parts(parts, axum::body::Body::from(bytes))
            }
        },
    );
    let app = service
        .router()
        .layer(correcting)
        .into_make_service_with_connect_info::<std::net::SocketAddr>();
    let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let joined = join(root, &url, &token);
    enroll_workflow_publisher(root, &url, &token, joined["accountId"].as_str().unwrap());
    let asked = run(&mut workflow_ask(root, "decision/release"), 0);
    let id = asked["requestId"].as_str().unwrap();
    run(
        env_cli(root, &url, &token).args(["answer", id, "--text", "Ship"]),
        0,
    );
    let first = run(env_cli(root, &url, &token).args(["get", id]), 0)["outcome"]["eventId"].clone();
    *pending.lock().unwrap() = Some(id.to_owned());
    fake_t3(
        root,
        "#!/bin/sh\nprintf '%s\\n' \"$*\" >> calls\necho 'Delivered.'\n",
    );
    let mut listen = cli(root)
        .env("PATH", root)
        .env("T3CODE_HOME", root)
        .args(["listen", "--t3-workflow", "--lease-seconds", "60"])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let get = |path: String| -> Value {
        ureq::get(format!("{url}/v1/{path}"))
            .header("x-meatbox-schema-version", "1")
            .header("authorization", format!("Bearer {token}"))
            .call()
            .unwrap()
            .body_mut()
            .read_json()
            .unwrap()
    };
    let start = Instant::now();
    let replacement = loop {
        assert!(start.elapsed() < std::time::Duration::from_secs(30));
        let outcome = &get(format!("requests/{id}"))["outcome"]["eventId"];
        if *outcome != first
            && get(format!("events/{}", outcome.as_str().unwrap()))["delivery"] == "acknowledged"
        {
            break outcome.as_str().unwrap().to_owned();
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    };
    assert!(listen.try_wait().unwrap().is_none());
    listen.kill().unwrap();
    listen.wait().unwrap();
    assert_eq!(
        get(format!("events/{}", first.as_str().unwrap()))["delivery"],
        "retired"
    );
    let calls = fs::read_to_string(root.join("calls")).unwrap();
    let calls: Vec<_> = calls.lines().collect();
    assert_eq!(calls.len(), 1);
    assert!(calls[0].ends_with(&format!("--id {replacement}")));
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn t3_workflow_submission_delivery_and_closeout() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    let joined = join(root, &url, &token);
    let account = joined["accountId"].as_str().unwrap();
    let call = |args: &[&str]| run(cli(root).args(args), 0);
    let proposed = WORKFLOW_CREDENTIAL;
    let publisher = enroll_workflow_publisher(root, &url, &token, account);
    let link = WORKFLOW_LINK;
    let workflow = json!({
        "runId":"run-demo","waitName":"decision/release","environmentId":"env-demo"
    });
    let ask = |wait: &str| workflow_ask(root, wait);
    let first = run(&mut ask("decision/release"), 0);
    let id = first["requestId"].as_str().unwrap();
    let request = &first["request"];
    assert_eq!(first["state"], "open");
    assert!(first.get("setup").is_none());
    assert_eq!(request["returnRoute"]["transport"], "outboundConsumer");
    assert_eq!(
        request["returnRoute"]["ownerConsumerId"],
        "t3-workflow-env-demo"
    );
    assert_eq!(request["presentation"]["threadUrl"], link);
    assert_eq!(
        first["cardUrl"],
        format!("meatbox://request?account={account}&id={id}")
    );
    let retry = run(&mut ask("decision/release"), 0);
    assert_eq!(retry["requestId"], id);
    assert_eq!(retry["cardUrl"], first["cardUrl"]);
    assert_eq!(retry["replayed"], true);
    let ambient = run(
        t3_cli(root, "unrelated").args(ask("decision/release").get_args()),
        0,
    );
    assert_eq!(ambient["requestId"], id);
    assert_eq!(ambient["request"]["returnRoute"], request["returnRoute"]);
    assert!(ambient.get("setup").is_none());
    assert_eq!(
        run(&mut ask("decision/review"), 3)["code"],
        "idempotency_key_conflict"
    );
    for args in [
        vec!["--owner", "worker"],
        vec!["--poll"],
        vec!["--wait"],
        vec!["--conversation", "other"],
        vec!["--webhook-url", "https://example.invalid/wake"],
        vec!["--t3-webhook-url", "https://example.invalid/wake"],
    ] {
        assert_eq!(
            run(ask("decision/release").args(args), 2)["code"],
            "invalid_args"
        );
    }

    run(
        env_cli(root, &url, &token).args(["answer", id, "--text", "Ship"]),
        0,
    );
    let event_call = |path: &str, body: Value| {
        ureq::post(format!("{url}/v1/events/{path}"))
            .header("x-meatbox-schema-version", "1")
            .header("authorization", format!("Bearer {publisher}"))
            .send_json(body)
    };
    let events: Value = event_call("pull", json!({"workflowAnswers":true,"leaseSeconds":30}))
        .unwrap()
        .body_mut()
        .read_json()
        .unwrap();
    let leased = &events["events"][0];
    let event_id = leased["eventId"].as_str().unwrap();
    let ack = json!({"eventId":event_id,"ownerConsumerId":leased["ownerConsumerId"],
        "conversationId":leased["conversationId"],"leaseId":leased["leaseId"],
        "routeRevision":request["returnRoute"]["routeRevision"],"workflowDelivery":"delivered"});
    for (key, value) in [
        ("routeRevision", json!(999)),
        ("leaseId", json!("lease_wrong")),
    ] {
        let mut stale = ack.clone();
        stale[key] = value;
        assert!(matches!(
            event_call(&format!("{event_id}/ack"), stale),
            Err(ureq::Error::StatusCode(409))
        ));
    }
    let mut unknown = ack.clone();
    unknown["workflowDelivery"] = json!("buffered");
    unknown["unknown"] = json!(true);
    assert!(matches!(
        event_call(&format!("{event_id}/ack"), unknown),
        Err(ureq::Error::StatusCode(422))
    ));
    event_call(
        &format!("{event_id}/nack"),
        json!({"leaseId":leased["leaseId"]}),
    )
    .unwrap();
    fake_t3(
        root,
        r#"#!/bin/sh
printf '%s\n' "$*" >> calls
if [ ! -f accepted ]; then : > accepted; exit 1; fi
echo 'Already delivered.'
"#,
    );
    let script = root.join("t3");
    let listen = |code| {
        run(
            cli(root).env("PATH", root).env("T3CODE_HOME", root).args([
                "listen",
                "--once",
                "--t3-workflow",
                "--lease-seconds",
                "60",
            ]),
            code,
        )
    };
    listen(1);
    assert_eq!(listen(0)["delivery"], "acknowledged");
    let calls = fs::read_to_string(root.join("calls")).unwrap();
    let calls: Vec<_> = calls.lines().collect();
    assert_eq!(calls.len(), 2);
    assert_eq!(calls[0], calls[1]);
    assert!(calls[0].contains("--run run-demo --wait decision/release --id evt_"));
    let mut workflow = workflow;
    workflow["waitSchema"] = json!(["requestId", "eventId"]);

    let mut manifest = json!({"presentation":{"question":"Ship?"},
        "interaction":{"kind":"response"},"t3Workflow":workflow});
    let file = root.join("workflow.json");
    fs::write(&file, manifest.to_string()).unwrap();
    let check = ["check", "--file", "workflow.json"];
    let unlinked = run(cli(root).args(check), 2);
    assert_eq!(unlinked["issues"][0]["code"], "missing_conversation_link");
    assert_eq!(
        run(t3_cli(root, "unrelated").args(check), 0)["routeReady"],
        true
    );
    let second = run(
        t3_cli(root, "unrelated").args(["ask", "--file", "workflow.json"]),
        0,
    );
    assert_eq!(
        second["request"]["identity"]["conversationId"],
        request["identity"]["conversationId"]
    );
    assert_eq!(second["request"]["returnRoute"], request["returnRoute"]);
    assert_eq!(
        second["request"]["presentation"]["threadUrl"],
        "t3-thread://v2/test/unrelated"
    );
    manifest["presentation"]["threadUrl"] = json!(link);
    fs::write(&file, manifest.to_string()).unwrap();
    let id = second["requestId"].as_str().unwrap();
    call(&[
        "cancel",
        id,
        "--base-revision",
        "1",
        "--reason",
        "Answered in T3",
        "--handled-elsewhere",
    ]);
    assert_eq!(
        call(&["get", id])["request"]["revision"]["state"],
        "handledElsewhere"
    );

    let stage = call(&[
        "ask",
        "--file",
        "workflow.json",
        "--staged",
        "--harness",
        "t3-workflow",
        "--wait-name",
        "decision/review",
    ]);
    assert_eq!(stage["state"], "staged");
    assert!(stage.get("setup").is_none());
    assert_ne!(
        stage["request"]["identity"]["conversationId"],
        request["identity"]["conversationId"]
    );
    let id = stage["requestId"].as_str().unwrap();
    assert_eq!(call(&["publish", id, "--revision", "1"])["state"], "open");
    run(
        env_cli(root, &url, &token).args(["answer", id, "--text", "Later"]),
        0,
    );
    fs::write(
        &script,
        format!(
            "#!/bin/sh\nfor id; do :; done\n({} ack \"$id\" >confirming 2>&1; \
             /bin/mv confirming confirmed) </dev/null >/dev/null 2>&1 &\necho 'Kept until a run waits for it.'\n",
            env!("CARGO_BIN_EXE_meatbox")
        ),
    )
    .unwrap();
    let buffered = listen(0);
    assert_eq!(buffered["delivery"], "transportAccepted");
    let confirmed = root.join("confirmed");
    let start = Instant::now();
    while !confirmed.exists() {
        assert!(start.elapsed() < std::time::Duration::from_secs(30));
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    let confirmed: Value = serde_json::from_slice(&fs::read(confirmed).unwrap()).unwrap();
    assert_eq!(confirmed["delivery"], "acknowledged");
    assert_eq!(listen(0)["events"], json!([]));
    assert_eq!(
        call(&["ack", buffered["eventId"].as_str().unwrap()])["delivery"],
        "acknowledged"
    );
    let mut nullable = manifest.clone();
    nullable["conversationId"] = Value::Null;
    fs::write(&file, nullable.to_string()).unwrap();
    let open = call(&["ask", "--file", "workflow.json"]);
    assert_eq!(open["state"], "open");
    let manual = call(&["ask", "--file", "workflow.json"]);

    fs::write(&file, manifest.to_string()).unwrap();
    let explicit = run(
        cli(root).args(["ask", "--file", "workflow.json", "--harness", "standalone"]),
        2,
    );
    assert_eq!(explicit["code"], "invalid_args");
    assert_eq!(
        explicit["message"],
        "Manifest t3Workflow requires --harness t3-workflow"
    );
    for key in ["conversationId", "standaloneOwnerId"] {
        let mut conflict = manifest.clone();
        conflict[key] = json!("other");
        fs::write(&file, conflict.to_string()).unwrap();
        assert_eq!(
            run(cli(root).args(["ask", "--file", "workflow.json"]), 2)["code"],
            "invalid_args"
        );
    }
    let mut incompatible = manifest.clone();
    incompatible["t3Workflow"]["waitSchema"] = json!(["answer"]);
    fs::write(&file, incompatible.to_string()).unwrap();
    assert_eq!(
        run(cli(root).args(["ask", "--file", "workflow.json"]), 2)["code"],
        "invalid_args"
    );
    manifest["t3Workflow"]["waitName"] = json!(" ");
    fs::write(&file, manifest.to_string()).unwrap();
    let issue = &run(cli(root).args(check), 2)["issues"][0];
    assert_eq!(issue["code"], "invalid_t3_workflow");
    assert_eq!(issue["path"], "/t3Workflow");

    let id = open["requestId"].as_str().unwrap();
    run(
        env_cli(root, &url, &token).args(["answer", id, "--text", "Ship"]),
        0,
    );
    let legacy = [
        "listen",
        "--once",
        "--jsonl",
        "--owner",
        "t3-workflow-env-demo",
    ];
    assert_eq!(run(cli(root).args(legacy), 2)["code"], "invalid_args");
    rusqlite::Connection::open(root.join("server/meatbox.sqlite3"))
        .unwrap()
        .execute(
            "UPDATE credentials SET workflow_environment_id=NULL WHERE credential_id=?",
            [proposed],
        )
        .unwrap();
    let wake = call(&legacy);
    assert_eq!(wake["t3Workflow"]["environmentId"], "env-demo");
    let id = manual["requestId"].as_str().unwrap();
    run(
        env_cli(root, &url, &token).args(["answer", id, "--text", "Ship"]),
        0,
    );
    let pending = call(&["wait", id]);
    assert_eq!(
        call(&["ack", pending["eventId"].as_str().unwrap()])["delivery"],
        "acknowledged"
    );
    task.abort();
}

async fn moving_service(root: &Path, strip_target_auth: bool) -> (String, String, String) {
    let old = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let new = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", old.local_addr().unwrap());
    let target = format!("http://{}", new.local_addr().unwrap());
    let service = Service::open(
        root.join("server"),
        url.clone(),
        true,
        Webhooks::AllowPrivate,
    )
    .await
    .unwrap();
    let token = service.bootstrap_token.clone().unwrap();
    let hidden = service.router().layer(axum::middleware::map_response(
        |mut response: axum::response::Response| async move {
            response.headers_mut().remove("x-meatbox-endpoint-moved");
            response
        },
    ));
    let mut destination = service.router();
    if strip_target_auth {
        destination = destination.layer(axum::middleware::map_request(
            |mut request: axum::extract::Request| async move {
                request.headers_mut().remove("authorization");
                request
            },
        ));
    }
    for (listener, app) in [(old, hidden), (new, destination)] {
        let app = app.into_make_service_with_connect_info::<std::net::SocketAddr>();
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    }
    join(root, &url, &token);
    (url, target, token)
}

fn saved_profile(root: &Path) -> Value {
    let active = fs::read_to_string(root.join("active")).unwrap();
    let profile = root.join("accounts").join(active).join("profile.json");
    serde_json::from_slice(&fs::read(profile).unwrap()).unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn migrate_saves_the_new_endpoint_without_a_moved_header() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (_, target, _) = moving_service(root, false).await;
    run(cli(root).args(["endpoint-migrate", &target]), 0);
    let saved = saved_profile(root);
    assert_eq!(saved["publicUrl"], target);
    assert_eq!(saved["lastMigrationSeq"], 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn migrate_requires_authenticated_access_through_the_target_before_committing() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, target, token) = moving_service(root, true).await;
    assert_eq!(
        run(cli(root).args(["endpoint-migrate", &target]), 5)["status"],
        401
    );
    let session: Value = ureq::get(format!("{url}/v1/session"))
        .header("x-meatbox-schema-version", "1")
        .header("authorization", format!("Bearer {token}"))
        .call()
        .unwrap()
        .body_mut()
        .read_json()
        .unwrap();
    assert_eq!(session["publicUrl"], url);
    assert_eq!(session["migrationSeq"], 0);
    assert_eq!(saved_profile(root)["publicUrl"], url);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn migrate_recovers_a_move_that_committed_without_a_receipt() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, target, token) = moving_service(root, false).await;
    let committed: Value = ureq::post(format!("{url}/v1/endpoint-migration"))
        .header("x-meatbox-schema-version", "1")
        .header("authorization", format!("Bearer {token}"))
        .send_json(json!({"toEndpoint":target,"ttlSeconds":86400,
            "expectedPublicUrl":url,"migrationSeq":0}))
        .unwrap()
        .body_mut()
        .read_json()
        .unwrap();
    assert_eq!(saved_profile(root)["publicUrl"], url);
    let recovered = run(cli(root).args(["endpoint-migrate", &target]), 0);
    assert_eq!(
        recovered["signedHeaderValue"],
        committed["signedHeaderValue"]
    );
    let saved = saved_profile(root);
    assert_eq!(saved["publicUrl"], target);
    assert_eq!(saved["lastMigrationSeq"], 1);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn download_verifies_current_reply_before_replacing_files() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let server = root.join("server");
    let (url, token, task) = serve(&server).await;
    join(root, &url, &token);
    let call = |args: &[&str]| run(cli(root).args(args), 0);
    call(&["project", "create", "demo"]);
    fs::write(root.join("source.txt"), "bytes").unwrap();
    let ask = call(&[
        "ask",
        "--thread-url",
        LINK,
        "-p",
        "demo",
        "--question",
        "Color?",
        "--attach",
        "source.txt",
        "--poll",
    ]);
    let rid = ask["requestId"].as_str().unwrap();
    let hex = hex::encode(sha2::Sha256::digest(b"bytes"));
    let digest = format!("sha256:{hex}");
    let name = format!("{}{}.txt", "a".repeat(250), "é".repeat(46));
    let file = json!({"filename":name,"digest":digest,"mediaType":"text/plain","byteSize":5});
    let submission = json!({"requestId":rid,"baseRevision":1,"idempotencyKey":"reply",
        "answer":{"kind":"response","text":"Red","wrapUp":false,"attachments":[file]}});
    fs::write(root.join("answer.json"), submission.to_string()).unwrap();
    call(&["answer", rid, "--file", "answer.json"]);
    let event = call(&["wait", rid, "--timeout", "5"]);
    assert_eq!(
        event["payload"]["submission"]["answer"]["attachments"][0],
        file
    );
    let wake = call(&["listen", "--once", "--jsonl"]);
    assert_eq!(wake["attachments"], json!([file]));
    let all = call(&["download", rid, "--out", "files"]);
    assert_eq!(all["files"][0]["verified"], true);
    assert_eq!(all["eventId"], event["eventId"]);
    let saved = format!("{}.txt", "a".repeat(250));
    assert_eq!(fs::read(root.join("files").join(saved)).unwrap(), b"bytes");
    let single = ["download", rid, &digest, "--out", "copy.txt"];
    call(&single);
    run(cli(root).args(single), 3);
    let copy = root.join("copy.txt");
    fs::write(&copy, "previous").unwrap();
    run(cli(root).args(single).arg("--force"), 0);
    assert_eq!(fs::read(&copy).unwrap(), b"bytes");
    let account = ask["request"]["authority"]["recipientId"].as_str().unwrap();
    fs::write(
        server
            .join("blobs")
            .join(account)
            .join(&hex[..2])
            .join(&hex),
        "wrong",
    )
    .unwrap();
    run(cli(root).args(single).arg("--force"), 1);
    assert_eq!(fs::read(&copy).unwrap(), b"bytes");
    task.abort();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn download_all_never_overwrites_a_file_from_the_same_command() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let (url, token, task) = serve(&root.join("server")).await;
    join(root, &url, &token);
    let call = |args: &[&str]| run(cli(root).args(args), 0);
    call(&["project", "create", "demo"]);
    fs::write(root.join("upper.pdf"), "upper").unwrap();
    fs::write(root.join("lower.pdf"), "lower").unwrap();
    let ask = call(&[
        "ask",
        "--thread-url",
        LINK,
        "-p",
        "demo",
        "--question",
        "Report?",
        "--attach",
        "upper.pdf",
        "--attach",
        "lower.pdf",
        "--poll",
    ]);
    let rid = ask["requestId"].as_str().unwrap();
    let file = |name: &str, bytes: &[u8]| {
        let digest = format!("sha256:{}", hex::encode(sha2::Sha256::digest(bytes)));
        json!({"filename":name,"digest":digest,"mediaType":"application/pdf","byteSize":5})
    };
    let files = [file("Report.pdf", b"upper"), file("report.pdf", b"lower")];
    let submission = json!({"requestId":rid,"baseRevision":1,"idempotencyKey":"reply",
        "answer":{"kind":"response","text":"Both","wrapUp":false,"attachments":files}});
    fs::write(root.join("answer.json"), submission.to_string()).unwrap();
    call(&["answer", rid, "--file", "answer.json"]);
    call(&["wait", rid, "--timeout", "5"]);
    fs::create_dir(root.join("files")).unwrap();
    fs::write(root.join("files/probe"), "").unwrap();
    let folds_case = root.join("files/PROBE").exists();
    let download = ["download", rid, "--out", "files", "--force"];
    run(cli(root).args(download), if folds_case { 2 } else { 0 });
    assert_eq!(fs::read(root.join("files/Report.pdf")).unwrap(), b"upper");
    if !folds_case {
        assert_eq!(fs::read(root.join("files/report.pdf")).unwrap(), b"lower");
    }
    task.abort();
}
