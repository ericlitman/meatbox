#[path = "support/pairing.rs"]
mod pairing;

use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64, Engine};
use ed25519_dalek::{Signature, VerifyingKey};
use meatbox_server::{bootstrap::Bootstrap, Service, Webhooks};
use pairing::{post, request, send};
use serde_json::{json, Value};

#[tokio::test]
async fn bootstrap_recovery_and_public_identity() {
    let dir = tempfile::tempdir().unwrap();
    let addr = "127.0.0.1:7420".parse().unwrap();
    let public = "https://inbox.example";
    let prepare = |url| Bootstrap::prepare(dir.path().into(), url, addr).unwrap();
    let (first, pending) = prepare(Some(format!("{public}/")));
    drop(pending);
    let db = rusqlite::Connection::open(dir.path().join("meatbox.sqlite3")).unwrap();
    let count = |table| {
        db.query_row(&format!("SELECT count(*) FROM {table}"), [], |r| {
            r.get::<_, u32>(0)
        })
        .unwrap()
    };
    assert_eq!(count("credentials"), 0);
    let (second, pending) = prepare(None);
    assert_ne!(first["proposalId"], second["proposalId"]);
    assert!(pending
        .unwrap()
        .commit(first["proposalId"].as_str().unwrap(), |_| Ok(()))
        .is_err());
    let (third, pending) = prepare(None);
    assert!(pending
        .unwrap()
        .commit(third["proposalId"].as_str().unwrap(), |_| Err::<(), _>(
            std::io::Error::other("disk full")
        ))
        .is_err());
    assert_eq!(
        (
            count("credentials"),
            count("projects"),
            count("pending_bootstrap")
        ),
        (0, 0, 1)
    );
    let (data, pending) = prepare(None);
    assert_eq!(first["accountId"], data["accountId"]);
    pending
        .unwrap()
        .commit(data["proposalId"].as_str().unwrap(), |_| Ok(()))
        .unwrap();
    assert_eq!(
        (
            count("credentials"),
            count("projects"),
            count("pending_bootstrap")
        ),
        (2, 1, 0)
    );
    let (locked, pending) = prepare(Some("https://other.example".into()));
    assert_eq!(locked["status"], "already_initialized");
    assert!(pending.is_none() && locked.get("ownerToken").is_none());
    let service = Service::listen_at(dir.path().into(), None, addr, true, Webhooks::PublicOnly)
        .await
        .unwrap();
    assert!(service.bootstrap_token.is_none());
    let router = service.router();
    let health = send(router.clone(), request("GET", "/health", None), Value::Null)
        .await
        .2;
    assert_eq!(health["endpoint"], public);
    let nonce = B64.encode([7; 32]);
    for (challenge, expected) in [("short", 400), (&nonce, 200)] {
        let (status, body) = post(
            router.clone(),
            "/v1/identity",
            None,
            json!({"challenge":challenge}),
        )
        .await;
        assert_eq!(status, expected);
        if status == 200 {
            let key = data["publicKeyEd25519"].as_str().unwrap();
            let id = data["accountId"].as_str().unwrap();
            let message = format!("meatbox-identity-v1\n{id}\n{key}\n{public}\n{nonce}");
            let signature = B64.decode(body["signature"].as_str().unwrap()).unwrap();
            VerifyingKey::from_bytes(&B64.decode(key).unwrap().try_into().unwrap())
                .unwrap()
                .verify_strict(
                    message.as_bytes(),
                    &Signature::from_slice(&signature).unwrap(),
                )
                .unwrap();
        }
    }
    let offer = post(
        router,
        "/v1/pair/offers",
        data["ownerToken"].as_str(),
        json!({"credentialKind":"owner_device","label":"device","allowAllProjects":true,
            "allowedOperations":["*"],"ttlSeconds":300}),
    )
    .await
    .1;
    assert!(offer["pairingUri"]
        .as_str()
        .unwrap()
        .contains("https%3A%2F%2Finbox.example"));
    let other = tempfile::tempdir().unwrap();
    drop(
        Service::listen_at(other.path().into(), None, addr, false, Webhooks::PublicOnly)
            .await
            .unwrap(),
    );
    let (unowned, pending) = Bootstrap::prepare(other.path().into(), None, addr).unwrap();
    assert_eq!(unowned["status"], "existing_unowned");
    assert!(pending.is_none());
}
