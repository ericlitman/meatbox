use axum::{
    body::{to_bytes, Body},
    extract::ConnectInfo,
    http::Request,
    Router,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use ed25519_dalek::{Signer, SigningKey};
use meatbox_core::migration::Migration;
use meatbox_server::{endpoint, Service};
use serde_json::{json, Value};
use std::{net::SocketAddr, sync::Arc};
use time::{Duration, OffsetDateTime};
use tokio::sync::Barrier;
use tower::ServiceExt;

async fn post(router: Router, path: &str, token: Option<&str>, body: Value) -> (u16, Value) {
    let mut request = Request::post(path)
        .header("content-type", "application/json")
        .header("x-meatbox-schema-version", "1")
        .extension(ConnectInfo("127.0.0.1:1234".parse::<SocketAddr>().unwrap()));
    if let Some(token) = token {
        request = request.header("authorization", format!("Bearer {token}"));
    }
    let response = router
        .oneshot(request.body(Body::from(body.to_string())).unwrap())
        .await
        .unwrap();
    let status = response.status().as_u16();
    let body = to_bytes(response.into_body(), usize::MAX).await.unwrap();
    (status, serde_json::from_slice(&body).unwrap())
}

#[tear_pbt::test]
fn pairing_single_use(seed: u8) {
    let count = usize::from(seed % 7) + 2;
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(async {
            let dir = tempfile::tempdir().unwrap();
            let service = Service::open(dir.path().into(), "https://inbox.example".into(), true)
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
    migration.to_endpoint = "http://127.0.0.1:7420".into();
    assert!(verify(&sign(&migration, false), "example", from, 0, now));
}
