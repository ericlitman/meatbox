#[path = "support/pairing.rs"]
mod pairing;

use axum::{extract::ConnectInfo, Router};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use meatbox_server::{Service, Webhooks};
use pairing::{post, request, send};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::net::SocketAddr;

const PATH: &str = "/v1/pair/requests";

async fn post_from(router: Router, ip: [u8; 4], path: &str, body: Value) -> (u16, Value) {
    let request = request("POST", path, None).extension(ConnectInfo(SocketAddr::from((ip, 1234))));
    let (status, _, body) = send(router, request, body).await;
    (status, body)
}

fn code(id: &str, owner: &Value, proposal: &Value) -> String {
    let fields = [
        owner["accountId"].as_str(),
        owner["publicKeyEd25519"].as_str(),
        owner["publicUrl"].as_str(),
        proposal["proposedCredentialId"].as_str(),
        proposal["proposedTokenHash"].as_str(),
    ];
    let mut text = fields.map(Option::unwrap).join("\n");
    if let Some(host) = proposal["environmentId"].as_str() {
        text.push_str(&format!(
            "\n{}\n{host}",
            proposal["purpose"].as_str().unwrap()
        ));
    }
    let hash = Sha256::digest(format!("meatbox-pair-request-v1\n{id}\n{text}"));
    let bits = u64::from_be_bytes(hash[..8].try_into().unwrap());
    (0..8)
        .map(|i| {
            b"0123456789ABCDEFGHJKMNPQRSTVWXYZ"[((bits >> (59 - i * 5)) & 31) as usize] as char
        })
        .collect()
}

#[tokio::test]
async fn approval_state_machine() {
    let dir = tempfile::tempdir().unwrap();
    let service = Service::open(
        dir.path().into(),
        "https://inbox.example".into(),
        true,
        Webhooks::PublicOnly,
    )
    .await
    .unwrap();
    let router = service.router();
    let owner = service.bootstrap_token.as_deref();
    let get = |path: &str, token| send(router.clone(), request("GET", path, token), Value::Null);
    let session = get("/v1/session", owner).await.2;
    assert_eq!(get(PATH, None).await.0, 401);
    let mut last = String::new();
    let proof = json!({"pollSecret":"secret"});
    for n in 0..11 {
        let credential = format!("cred_{}", B64.encode([n; 16]));
        let token = if n == 2 {
            format!("mbx_owner_device_{credential}.short")
        } else {
            format!("mbx_owner_device_{credential}.{}", B64.encode([n; 32]))
        };
        let proposal = json!({"deviceName":"device", "proposedCredentialId":credential,
            "proposedTokenHash":hex::encode(Sha256::digest(&token)),
            "pollSecretHash":hex::encode(Sha256::digest("secret"))});
        let (status, data) = post(router.clone(), PATH, None, proposal.clone()).await;
        if n == 10 {
            assert_eq!(status, 429);
            break;
        }
        assert_eq!(status, 201);
        let id = data["requestId"].as_str().unwrap();
        let decision = format!("{PATH}/{id}/decision");
        last = format!("{PATH}/{id}/status");
        let poll = |value| post(router.clone(), &last, None, value);
        assert_eq!(poll(proof.clone()).await.1["status"], "pending");
        let list = get("/v1/pair/requests?waitSeconds=30", owner).await.2;
        assert_eq!(list["requests"][0]["requestId"], id);
        let decide = |value| post(router.clone(), &decision, owner, value);
        if n == 0 {
            rusqlite::Connection::open(dir.path().join("meatbox.sqlite3"))
                .unwrap()
                .execute("UPDATE pair_requests SET expires_at=0", [])
                .unwrap();
            assert_eq!(poll(proof.clone()).await.0, 410);
            assert_eq!(decide(json!({"approve":false})).await.0, 404);
        } else if n == 1 {
            assert_eq!(decide(json!({"approve":false})).await.0, 200);
            assert_eq!(poll(proof.clone()).await.1["status"], "denied");
        } else {
            assert_eq!(
                decide(json!({"approve":true,"code":"INVALID!"})).await.0,
                400
            );
            let approval = json!({"approve":true,"code":code(id,&session,&proposal)});
            let (a, b) = tokio::join!(decide(approval.clone()), decide(approval));
            assert!(matches!((a.0, b.0), (200, 404) | (404, 200)));
            assert_eq!(poll(proof.clone()).await.1["status"], "approved");
            assert_eq!(
                send(
                    router.clone(),
                    request("GET", "/v1/session", Some(&token)),
                    Value::Null
                )
                .await
                .0,
                401
            );
            let finish = json!({"pollSecret":"secret","proposedToken":token});
            if n == 2 {
                assert_eq!(poll(finish).await.0, 403);
                assert_eq!(poll(proof.clone()).await.1["status"], "approved");
                continue;
            }
            if n == 3 {
                let wrong = format!("mbx_owner_device_{credential}.{}", B64.encode([0; 32]));
                assert_eq!(
                    poll(json!({"pollSecret":"secret","proposedToken":wrong}))
                        .await
                        .0,
                    403
                );
            }
            let (a, b) = tokio::join!(poll(finish.clone()), poll(finish));
            assert_eq!(a.1["status"], "completed");
            assert_eq!(b.1["status"], "completed");
            assert_eq!(
                send(
                    router.clone(),
                    request("GET", "/v1/session", Some(&token)),
                    Value::Null
                )
                .await
                .2["credentialId"],
                credential
            );
        }
    }
    for n in 3..11 {
        let bad = json!({"pollSecret":"incorrect","waitSeconds":30});
        assert_eq!(
            post(router.clone(), &last, None, bad).await.0,
            if n < 10 { 403 } else { 429 }
        );
    }
    let (status, body) = post(router.clone(), &last, None, proof.clone()).await;
    assert_eq!((status, &body["code"]), (429, &json!("rate_limited")));
    let (status, body) = post_from(router, [127, 0, 0, 2], &last, proof).await;
    assert_eq!((status, &body["status"]), (200, &json!("completed")));
}

#[tokio::test]
async fn rate_limited_callers_cannot_use_valid_secrets() {
    let dir = tempfile::tempdir().unwrap();
    let service = Service::open(
        dir.path().into(),
        "https://inbox.example".into(),
        true,
        Webhooks::PublicOnly,
    )
    .await
    .unwrap();
    let router = service.router();
    let owner = service.bootstrap_token.as_deref();
    let credential = format!("cred_{}", B64.encode([1; 16]));
    let token_hash = hex::encode(Sha256::digest("token"));
    let proposal = json!({"deviceName":"device","proposedCredentialId":credential,
        "proposedTokenHash":token_hash,"pollSecretHash":hex::encode(Sha256::digest("secret"))});
    let (status, pending) = post(router.clone(), PATH, None, proposal).await;
    assert_eq!(status, 201);
    let poll = format!("{PATH}/{}/status", pending["requestId"].as_str().unwrap());
    let scope = json!({"environmentId":"demo","allowAllProjects":true,"approvedProjectIds":[]});
    let (status, minted) = post(router.clone(), "/v1/pair/grants", owner, scope).await;
    assert_eq!(status, 201);
    let grant = minted["grant"].as_str().unwrap();
    let exchange = |grant: &str| {
        json!({"grant":grant,"environmentId":"demo","proposedCredentialId":credential,
            "proposedTokenHash":token_hash})
    };
    for (ip, path, valid, wrong, expected) in [
        (
            [192, 0, 2, 1],
            poll.as_str(),
            json!({"pollSecret":"secret"}),
            json!({"pollSecret":"incorrect"}),
            "pending",
        ),
        (
            [192, 0, 2, 2],
            "/v1/pair/grants/exchange",
            exchange(grant),
            exchange(&format!("{grant}x")),
            "completed",
        ),
    ] {
        for _ in 0..10 {
            let (status, _) = post_from(router.clone(), ip, path, wrong.clone()).await;
            assert_eq!(status, 403, "{path}");
        }
        for body in [wrong, valid.clone()] {
            let (status, body) = post_from(router.clone(), ip, path, body).await;
            assert_eq!(
                (status, &body["code"]),
                (429, &json!("rate_limited")),
                "{path}"
            );
        }
        let fresh = [198, 51, 100, ip[3]];
        let (status, body) = post_from(router.clone(), fresh, path, valid).await;
        assert_eq!((status, &body["status"]), (200, &json!(expected)), "{path}");
    }
}

#[tokio::test]
async fn publisher_is_bound_to_approved_purpose_environment_and_projects() {
    let dir = tempfile::tempdir().unwrap();
    let service = Service::open(
        dir.path().into(),
        "https://inbox.example".into(),
        true,
        Webhooks::PublicOnly,
    )
    .await
    .unwrap();
    let router = service.router();
    let owner = service.bootstrap_token.as_deref();
    let account = send(
        router.clone(),
        request("GET", "/v1/session", owner),
        Value::Null,
    )
    .await
    .2;
    let project = post(
        router.clone(),
        "/v1/projects",
        owner,
        json!({"slug":"test"}),
    )
    .await
    .1;
    let allowed = &project["projectId"];
    assert!(allowed.is_string());
    let id = format!("cred_{}", B64.encode([7; 16]));
    let token = format!("mbx_publisher_{id}.{}", B64.encode([8; 32]));
    let mut proposal = json!({
        "deviceName":"Workflow publisher","purpose":"publisher","proposedCredentialId":id,
        "proposedTokenHash":hex::encode(Sha256::digest(&token)),
        "pollSecretHash":hex::encode(Sha256::digest("proof"))
    });
    assert_eq!(
        post(router.clone(), PATH, None, proposal.clone()).await.0,
        400
    );
    proposal["environmentId"] = json!("env-demo");
    for (field, value) in [
        ("approvedProjectIds", json!([allowed])),
        ("workflowEnvironmentId", json!("env-demo")),
    ] {
        let mut extra = proposal.clone();
        extra[field] = value;
        assert_eq!(post(router.clone(), PATH, None, extra).await.0, 422);
    }
    let (status, pending) = post(router.clone(), PATH, None, proposal.clone()).await;
    assert_eq!(status, 201);
    let rid = pending["requestId"].as_str().unwrap();
    let expected = code(rid, &account, &proposal);
    assert_eq!(pending["code"], expected);
    let path = format!("{PATH}/{rid}/decision");
    let decide = |body| post(router.clone(), &path, owner, body);
    for (field, value) in [
        ("environmentId", "other"),
        ("purpose", "workflow_publisher"),
    ] {
        let mut changed = proposal.clone();
        changed[field] = json!(value);
        assert_eq!(decide(json!({"approve":true, "code":code(rid,&account,&changed),"approvedProjectIds":[allowed]})).await.0,400);
    }
    for ids in [json!([]), json!([allowed, allowed]), Value::Null] {
        assert_eq!(
            decide(json!({"approve":true,"code":expected,"approvedProjectIds":ids}))
                .await
                .0,
            400
        );
    }
    assert_eq!(
        decide(json!({"approve":true,"code":expected,"approvedProjectIds":[allowed]}))
            .await
            .0,
        200
    );
    let complete = json!({"pollSecret":"proof","proposedToken":token});
    let response = post(
        router.clone(),
        &format!("{PATH}/{rid}/status"),
        None,
        complete,
    )
    .await;
    assert_eq!(response.1["status"], "completed");
    let caller = Some(token.as_str());
    let session = send(
        router.clone(),
        request("GET", "/v1/session", caller),
        Value::Null,
    )
    .await
    .2;
    assert_eq!(session["credentialKind"], "publisher");
    assert_eq!(session["allowedProjectIds"], json!([allowed]));
    assert_eq!(session["allowAllProjects"], false);
    assert!(session["workflowEnvironmentId"].is_null());
    assert_eq!(
        post(
            router.clone(),
            "/v1/projects",
            caller,
            json!({"slug":"denied"})
        )
        .await
        .0,
        403
    );
    for field in [
        "conversationId",
        "t3Workflow",
        "waitSchema",
        "runId",
        "waitName",
    ] {
        let mut body = json!({"idempotencyKey":field, "mode":"publish","project":"test",
            "interaction":{"kind":"response"},"returnRoute":{"transport":"outboundConsumer","ownerConsumerId":"ordinary"}});
        body[field] = json!("t3-workflow-fake");
        assert_eq!(
            post(router.clone(), "/v1/requests", caller, body).await.0,
            403
        );
    }
}

#[tokio::test]
async fn publisher_state_tracks_cli_enrollment_for_one_environment() {
    let dir = tempfile::tempdir().unwrap();
    let service = Service::open(
        dir.path().into(),
        "https://inbox.example".into(),
        true,
        Webhooks::PublicOnly,
    )
    .await
    .unwrap();
    let router = service.router();
    let owner = service.bootstrap_token.as_deref();
    let get = |path: &str| send(router.clone(), request("GET", path, owner), Value::Null);
    let state = || get("/v1/pair/requests?publisherEnvironmentId=demo");
    assert!(get(PATH).await.2.get("publisher").is_none());
    assert_eq!(state().await.2["publisher"], "absent");
    let project = post(
        router.clone(),
        "/v1/projects",
        owner,
        json!({"slug":"test"}),
    )
    .await
    .1;
    let project = &project["projectId"];
    let installation = json!({"environmentId":"demo","projects":{"instance":project}});
    assert_eq!(
        post(router.clone(), "/v1/t3/installations", owner, installation)
            .await
            .0,
        201
    );
    assert_eq!(state().await.2["publisher"], "absent");

    let mut publishers = Vec::new();
    for (n, purpose, waiting, issued) in [
        (1, "workflow_publisher", "absent", "absent"),
        (2, "publisher", "pending", "enrolled"),
        (3, "publisher", "pending", "enrolled"),
    ] {
        let id = format!("cred_{}", B64.encode([n; 16]));
        let token = format!("mbx_publisher_{id}.{}", B64.encode([n; 32]));
        let proposal = json!({
            "deviceName":"T3 demo","purpose":purpose,"environmentId":"demo",
            "proposedCredentialId":id,"proposedTokenHash":hex::encode(Sha256::digest(&token)),
            "pollSecretHash":hex::encode(Sha256::digest("proof"))
        });
        let (status, pending) = post(router.clone(), PATH, None, proposal).await;
        assert_eq!(status, 201);
        assert_eq!(state().await.2["publisher"], waiting);
        let rid = pending["requestId"].as_str().unwrap();
        let approval =
            json!({"approve":true,"code":pending["code"],"approvedProjectIds":[project]});
        assert_eq!(
            post(
                router.clone(),
                &format!("{PATH}/{rid}/decision"),
                owner,
                approval
            )
            .await
            .0,
            200
        );
        let approved = state().await.2;
        assert_eq!(approved["requests"], json!([]));
        assert_eq!(approved["publisher"], waiting);
        let proof = json!({"pollSecret":"proof","proposedToken":token});
        let result = post(router.clone(), &format!("{PATH}/{rid}/status"), None, proof).await;
        assert_eq!(result.1["status"], "completed");
        assert_eq!(state().await.2["publisher"], issued);
        assert_eq!(
            get("/v1/pair/requests?publisherEnvironmentId=other")
                .await
                .2["publisher"],
            "absent"
        );
        if purpose == "publisher" {
            publishers.push(id);
        }
    }
    for id in publishers {
        let revoke = format!("/v1/credentials/{id}/revoke");
        assert_eq!(post(router.clone(), &revoke, owner, json!({})).await.0, 200);
    }
    assert_eq!(state().await.2["publisher"], "absent");
}

#[tokio::test]
async fn owner_grants_are_single_use_environment_bound_and_never_pending() {
    let dir = tempfile::tempdir().unwrap();
    let service = Service::open(
        dir.path().into(),
        "https://inbox.example".into(),
        true,
        Webhooks::PublicOnly,
    )
    .await
    .unwrap();
    let router = service.router();
    let owner = service.bootstrap_token.as_deref();
    let project = post(
        router.clone(),
        "/v1/projects",
        owner,
        json!({"slug":"demo"}),
    )
    .await
    .1;
    let project = &project["projectId"];
    let db = rusqlite::Connection::open(dir.path().join("meatbox.sqlite3")).unwrap();
    let mint = |token, body| post(router.clone(), "/v1/pair/grants", token, body);
    let exchange = |body| post(router.clone(), "/v1/pair/grants/exchange", None, body);
    for (all, ids) in [
        (false, json!([])),
        (true, json!([project])),
        (false, json!([project, project])),
    ] {
        let body = json!({"environmentId":"test","allowAllProjects":all,"approvedProjectIds":ids});
        assert_eq!(mint(owner, body).await.0, 400);
    }
    for (n, host, all, ids) in [
        (1, "explicit", false, json!([project])),
        (2, "all", true, json!([])),
        (3, "expired", true, json!([])),
    ] {
        let scope = json!({"environmentId":host,"allowAllProjects":all,"approvedProjectIds":ids});
        assert_eq!(mint(None, scope.clone()).await.0, 401);
        let (status, grant) = mint(owner, scope.clone()).await;
        assert_eq!(status, 201);
        assert_eq!(
            db.query_row(
                "SELECT expires_at-created_at FROM publisher_grants WHERE environment_id=?",
                [host],
                |row| row.get::<_, i64>(0)
            )
            .unwrap(),
            300
        );
        let path = format!("{PATH}?publisherEnvironmentId={host}");
        let state = || send(router.clone(), request("GET", &path, owner), Value::Null);
        let before = state().await.2;
        assert_eq!(before["requests"], json!([]));
        assert_eq!(before["publisher"], "absent");
        let credential = format!("cred_{}", B64.encode([n; 16]));
        let token = format!("mbx_publisher_{credential}.{}", B64.encode([n; 32]));
        let mut body = json!({"grant":grant["grant"],"environmentId":"wrong",
            "proposedCredentialId":credential,"proposedTokenHash":hex::encode(Sha256::digest(&token))});
        assert_eq!(exchange(body.clone()).await.0, 403);
        body["environmentId"] = json!(host);
        if host == "expired" {
            db.execute(
                "UPDATE publisher_grants SET expires_at=0 WHERE environment_id=?",
                [host],
            )
            .unwrap();
            assert_eq!(exchange(body).await.0, 410);
            continue;
        }
        let mut wrong_secret = body.clone();
        wrong_secret["grant"] = json!(format!("{}x", grant["grant"].as_str().unwrap()));
        assert_eq!(exchange(wrong_secret).await.0, 403);
        assert_eq!(
            exchange(body.clone()).await,
            (200, json!({"status":"completed"}))
        );
        assert_eq!(exchange(body).await.0, 403);
        assert_eq!(state().await.2["publisher"], "enrolled");
        let session = send(
            router.clone(),
            request("GET", "/v1/session", Some(&token)),
            Value::Null,
        )
        .await
        .2;
        assert_eq!(session["credentialId"], credential);
        assert_eq!(session["credentialKind"], "publisher");
        assert_eq!(session["allowedOperations"], json!(["publish"]));
        assert_eq!(session["allowAllProjects"], all);
        assert_eq!(session["allowedProjectIds"], ids);
        assert!(session["workflowEnvironmentId"].is_null());
        assert_eq!(
            post(router.clone(), "/v1/pair/grants", Some(&token), scope)
                .await
                .0,
            403
        );
    }
}
