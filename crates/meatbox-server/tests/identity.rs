#[path = "support/pairing.rs"]
mod pairing;

use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use ed25519_dalek::{Signer, SigningKey};
use meatbox_core::migration::Migration;
use meatbox_server::{endpoint, Service, Webhooks};
use pairing::{post, request, send};
use serde_json::{json, Value};
use std::sync::Arc;
use time::{Duration, OffsetDateTime};
use tokio::sync::Barrier;

#[tear_pbt::test]
fn pairing_single_use(seed: u8) {
    let count = usize::from(seed % 7) + 2;
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async {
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
            let (status, offer) = post(
                router.clone(),
                "/v1/pair/offers",
                service.bootstrap_token.as_deref(),
                json!({"credentialKind":"publisher","label":"job","allowedOperations":["publish"],
                   "allowAllProjects":false,"allowedProjectIds":[],"ttlSeconds":60,
                   "includeShortCode":true}),
            )
            .await;
            assert_eq!(status, 201);
            let barrier = Arc::new(Barrier::new(count));
            let mut tasks = tokio::task::JoinSet::new();
            for i in 0..count {
                let barrier = barrier.clone();
                let router = router.clone();
                let field = if i % 2 == 0 { "token" } else { "shortCode" };
                let input = json!({(field):offer[field],"deviceName":"job",
                "credentialKind":"owner_device","allowAllProjects":true});
                tasks.spawn(async move {
                    barrier.wait().await;
                    post(router, "/v1/pair/exchange", None, input).await
                });
            }
            let mut winners = 0;
            while let Some(result) = tasks.join_next().await {
                let (status, data) = result.unwrap();
                match status {
                    200 => {
                        winners += 1;
                        assert_eq!(data["credentialKind"], "publisher");
                        let token = data["token"].as_str();
                        let session = request("GET", "/v1/session", token);
                        let (_, _, session) = send(router.clone(), session, Value::Null).await;
                        assert_eq!(session["label"], "job (job)");
                    }
                    409 => assert_eq!(data["code"], "pairing_token_used"),
                    _ => panic!("{status} {data}"),
                }
            }
            assert_eq!(winners, 1);
        });
}

#[tear_pbt::test]
fn migration_requires_a_fresh_signed_move(seed: u8) {
    let key = SigningKey::from_bytes(&[seed; 32]);
    let pin = B64.encode(key.verifying_key().as_bytes());
    let now = OffsetDateTime::from_unix_timestamp(1_800_000_000).unwrap();
    let mut migration = Migration {
        account_id: "example".into(),
        from_endpoint: "https://old.example".into(),
        to_endpoint: "https://new.example".into(),
        seq: u64::from(seed) + 1,
        issued_at: "2027-01-15T08:00:00Z".parse().unwrap(),
        expires_at: "2027-01-15T08:01:00Z".parse().unwrap(),
    };
    let sign = |m: &Migration, tamper: bool| {
        let body = m.canonical();
        let mut sig = key.sign(&Migration::message(body.as_bytes())).to_bytes();
        if tamper {
            sig[usize::from(seed) % 64] ^= 1;
        }
        format!("{}.{}", B64.encode(body), B64.encode(sig))
    };
    let valid = sign(&migration, false);
    let verify = |header: &str, account: &str, from: &str, seq: u64, at: OffsetDateTime| {
        endpoint::verify(header, &pin, account, from, seq, at).is_some()
    };
    let from = "https://old.example/";
    assert!(verify(&valid, "example", from, migration.seq - 1, now));
    assert!(!verify(&sign(&migration, true), "example", from, 0, now));
    assert!(!verify(&valid, "other", from, 0, now));
    assert!(!verify(&valid, "example", "https://other.example", 0, now));
    assert!(!verify(&valid, "example", from, migration.seq, now));
    assert!(!verify(
        &valid,
        "example",
        from,
        0,
        now + Duration::seconds(60)
    ));
    assert!(!verify(
        &valid,
        "example",
        from,
        0,
        now - Duration::seconds(301)
    ));
    migration.to_endpoint = "http://new.example".into();
    assert!(!verify(&sign(&migration, false), "example", from, 0, now));
    migration.to_endpoint = "https://old.example/next".into();
    assert!(!verify(&sign(&migration, false), "example", from, 0, now));
    migration.to_endpoint = "http://127.0.0.1:7420".into();
    assert!(verify(&sign(&migration, false), "example", from, 0, now));
}

#[test]
fn loopback_targets_match_the_app_allowlist() {
    for (target, allowed) in [
        ("http://127.0.0.1:7420", true),
        ("http://localhost:7420", true),
        ("http://[::1]:7420", true),
        ("http://127.0.0.2:7420", false),
    ] {
        assert_eq!(endpoint::valid_target(target), allowed, "{target}");
    }
}

#[tokio::test]
async fn owner_can_reverse_https_only_to_loopback() {
    let dir = tempfile::tempdir().unwrap();
    let local = "http://127.0.0.1:7420";
    let public = "https://new.example";
    let service = Service::open(dir.path().into(), local.into(), true, Webhooks::PublicOnly)
        .await
        .unwrap();
    let owner = service.bootstrap_token.as_deref();
    let (_, _, session) = send(
        service.router(),
        request("GET", "/v1/session", owner),
        Value::Null,
    )
    .await;
    for (seq, from, to) in [(0, local, public), (1, public, local)] {
        let commit = |target: &str| {
            post(
                service.router(),
                "/v1/endpoint-migration",
                owner,
                json!({"expectedPublicUrl":from,"migrationSeq":seq,"toEndpoint":target,"ttlSeconds":60}),
            )
        };
        assert_eq!(commit("http://remote.invalid").await.0, 400);
        let (status, receipt) = commit(to).await;
        assert_eq!(status, 201);
        let signed = endpoint::verify(
            receipt["signedHeaderValue"].as_str().unwrap(),
            session["publicKeyEd25519"].as_str().unwrap(),
            session["accountId"].as_str().unwrap(),
            from,
            seq,
            OffsetDateTime::now_utc(),
        )
        .unwrap();
        assert_eq!((signed.seq, signed.to_endpoint.as_str()), (seq + 1, to));
    }
}

#[tokio::test]
async fn inferred_endpoint_follows_the_bind_address() {
    let dir = tempfile::tempdir().unwrap();
    for port in [7420, 7421] {
        let addr = std::net::SocketAddr::from(([127, 0, 0, 1], port));
        let service = Service::listen_at(dir.path().into(), None, addr, true, Webhooks::PublicOnly)
            .await
            .unwrap();
        assert_eq!(*service.endpoints().borrow(), format!("http://{addr}"));
    }
}

#[tokio::test]
async fn a_matching_startup_url_is_saved_as_explicit() {
    let dir = tempfile::tempdir().unwrap();
    let confirmed = "http://127.0.0.1:7420";
    for (url, port) in [(None, 7420), (Some(confirmed), 7420), (None, 7421)] {
        let addr = std::net::SocketAddr::from(([127, 0, 0, 1], port));
        let url = url.map(Into::into);
        let service = Service::listen_at(dir.path().into(), url, addr, true, Webhooks::PublicOnly)
            .await
            .unwrap();
        assert_eq!(*service.endpoints().borrow(), confirmed);
    }
}

#[tokio::test]
async fn owner_contracts() {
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
    let owner = service.bootstrap_token.clone();
    let owner = owner.as_deref();
    let id = owner
        .unwrap()
        .split_once('.')
        .unwrap()
        .0
        .split_once("_cred_")
        .unwrap()
        .1;
    let revoke = format!("/v1/credentials/cred_{id}/revoke");
    let (status, data) = post(router.clone(), &revoke, owner, json!({})).await;
    assert_eq!(
        (status, data["code"].as_str()),
        (409, Some("last_owner_credential"))
    );

    let session = request("GET", "/v1/session", None)
        .header("authorization", format!("bearer  {}", owner.unwrap()));
    assert_eq!(send(router.clone(), session, Value::Null).await.0, 200);

    let (_, project) = post(
        router.clone(),
        "/v1/projects",
        owner,
        json!({"slug":"alpha","mark":"A"}),
    )
    .await;
    let path = format!("/v1/projects/{}", project["projectId"].as_str().unwrap());
    for (method, target) in [("POST", "/v1/projects"), ("PATCH", path.as_str())] {
        let clash = request(method, target, owner);
        let (status, _, _) = send(router.clone(), clash, json!({"slug":"prj_alpha"})).await;
        assert_eq!(status, 400, "{method}");
    }
    let patch = |body| send(router.clone(), request("PATCH", &path, owner), body);
    assert_eq!(patch(json!({})).await.2["mark"], "A");
    assert_eq!(patch(json!({"mark":null})).await.2["mark"], Value::Null);

    let duplicate = json!({"credentialKind":"publisher","label":"job",
        "allowedProjectIds":[project["projectId"], project["projectId"]],"ttlSeconds":60});
    assert_eq!(
        post(router.clone(), "/v1/pair/offers", owner, duplicate)
            .await
            .0,
        400
    );

    let (_, config, _) = send(
        router.clone(),
        request("GET", "/v1/config", owner),
        Value::Null,
    )
    .await;
    let etag = config["etag"].to_str().unwrap().to_owned();
    for path in ["/v1/projects", "/v1/session", "/v1/credentials"] {
        let (status, headers, _) =
            send(router.clone(), request("GET", path, owner), Value::Null).await;
        assert_eq!(status, 200, "{path}");
        assert_eq!(headers["cache-control"], "private, no-cache", "{path}");
        assert_eq!(headers["vary"], "Authorization", "{path}");
    }
    for (candidates, status) in [
        (vec!["\"other\"", etag.as_str()], 304),
        (vec!["\"a,*,b\""], 200),
    ] {
        let mut cached = request("GET", "/v1/config", owner);
        for candidate in candidates {
            cached = cached.header("if-none-match", candidate);
        }
        let (code, headers, _) = send(router.clone(), cached, Value::Null).await;
        assert_eq!(code, status);
        assert_eq!(headers["cache-control"], "private, no-cache");
        assert_eq!(headers["vary"], "Authorization");
    }

    let manager = json!({"credentialKind":"owner_device","label":"phone","ttlSeconds":60,
        "allowedOperations":["*"],"allowAllProjects":true});
    let (_, manager) = post(router.clone(), "/v1/pair/offers", owner, manager).await;
    let inspect = json!({"token":manager["token"]});
    let (_, inspected) = post(router.clone(), "/v1/pair/inspect", None, inspect).await;
    assert_eq!(inspected["manages"], true);
    let offer = json!({"credentialKind":"publisher","label":"job","ttlSeconds":60,
        "includeShortCode":true});
    let (_, offer) = post(router.clone(), "/v1/pair/offers", owner, offer).await;
    for field in ["token", "shortCode"].repeat(6) {
        let inspect = json!({(field):offer[field]});
        let (status, inspected) = post(router.clone(), "/v1/pair/inspect", None, inspect).await;
        assert_eq!(
            (status, &inspected["manages"]),
            (200, &json!(false)),
            "{field}"
        );
    }
    let exchange = json!({"shortCode":offer["shortCode"],"deviceName":"job"});
    let (status, joined) = post(router.clone(), "/v1/pair/exchange", None, exchange).await;
    assert_eq!((status, &joined["manages"]), (200, &json!(false)));
    let guess = json!({"token":"guess"});
    for status in [404; 10].into_iter().chain([429]) {
        assert_eq!(
            post(router.clone(), "/v1/pair/inspect", None, guess.clone())
                .await
                .0,
            status
        );
    }

    let moved = json!({"toEndpoint":"https://new.example","ttlSeconds":60,
        "expectedPublicUrl":"https://inbox.example","migrationSeq":0});
    let mut endpoints = service.endpoints();
    let commit = |body| post(router.clone(), "/v1/endpoint-migration", owner, body);
    let first = commit(moved.clone()).await;
    assert_eq!(first.0, 201);
    assert!(endpoints.has_changed().unwrap());
    assert_eq!(*endpoints.borrow_and_update(), "https://new.example");
    let second = commit(moved.clone()).await;
    assert_eq!(second.0, 200);
    assert_eq!(second.1, first.1);
    let mut stale = moved.clone();
    stale["toEndpoint"] = json!("https://other.example");
    assert_eq!(commit(stale).await.0, 409);
    assert!(!endpoints.has_changed().unwrap());
    let current = send(
        router.clone(),
        request("GET", "/v1/session", owner),
        Value::Null,
    )
    .await
    .2;
    assert_eq!(current["migrationSeq"], 1);
    assert_eq!(current["publicUrl"], "https://new.example");
    let health = send(router.clone(), request("GET", "/health", None), Value::Null)
        .await
        .2;
    assert_eq!(health["endpoint"], current["publicUrl"]);
    let config = send(
        router.clone(),
        request("GET", "/v1/config", owner),
        Value::Null,
    )
    .await
    .2;
    assert_eq!(config["publicUrl"], current["publicUrl"]);
    let offer = post(
        router.clone(),
        "/v1/pair/offers",
        owner,
        json!({
            "credentialKind":"owner_device", "label":"phone", "ttlSeconds":300,
            "includeShortCode":true, "allowedOperations":["*"], "allowAllProjects":true
        }),
    )
    .await
    .1;
    assert!(offer["pairingUri"]
        .as_str()
        .unwrap()
        .contains("https%3A%2F%2Fnew.example"));
    assert_eq!(offer["shortCode"].as_str().unwrap().len(), 8);
    drop((router, service));
    assert!(Service::open(
        dir.path().into(),
        "https://inbox.example".into(),
        false,
        Webhooks::PublicOnly
    )
    .await
    .is_err());
    let service = Service::open(
        dir.path().into(),
        "https://new.example".into(),
        false,
        Webhooks::PublicOnly,
    )
    .await
    .unwrap();
    for (host, forwarded, proto, notified) in [
        ("inbox.example", None, Some("https"), true),
        ("new.example", None, Some("https"), false),
        ("inbox.example", None, Some("http"), false),
        ("inbox.example", None, None, false),
        ("127.0.0.1:7420", Some("inbox.example"), Some("https"), true),
        (
            "127.0.0.1:7420",
            Some("new.example, proxy.example"),
            Some("https"),
            false,
        ),
    ] {
        let mut call =
            request("POST", "/v1/credentials/missing/revoke", owner).header("host", host);
        if let Some(proto) = proto {
            call = call.header("x-forwarded-proto", proto);
        }
        if let Some(forwarded) = forwarded {
            call = call.header("x-forwarded-host", forwarded);
        }
        let (status, headers, _) = send(service.router(), call, json!({})).await;
        assert_eq!(status, 404);
        assert_eq!(
            headers.contains_key("x-meatbox-endpoint-moved"),
            notified,
            "{host} {forwarded:?}"
        );
    }
}
