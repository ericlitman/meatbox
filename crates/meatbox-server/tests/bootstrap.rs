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

#[tokio::test]
async fn remote_claim_requires_signed_unexpired_proposal_and_recovers_by_session() {
    use ed25519_dalek::{Signer, SigningKey};
    use sha2::{Digest, Sha256};
    for expired in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let key = SigningKey::from_bytes(&[8; 32]);
        let endpoint = "https://inbox.example:7443";
        let addr = "127.0.0.1:7420".parse().unwrap();
        let description = meatbox_server::bootstrap::remote(
            dir.path().into(),
            endpoint.into(),
            "install-test".into(),
            B64.encode(key.verifying_key().to_bytes()),
        )
        .unwrap();
        assert!(!description.to_string().contains("mbx_"));
        let claim = &description["claim"];
        let canonical = format!(
            "meatbox-bootstrap-v1\n{}\n{}\n{endpoint}\ninstall-test\n{}\n{}\n{}",
            claim["accountId"].as_str().unwrap(),
            claim["publicKeyEd25519"].as_str().unwrap(),
            claim["proposalId"].as_str().unwrap(),
            claim["claimPublicKey"].as_str().unwrap(),
            claim["expiresAt"]
        );
        let server = VerifyingKey::from_bytes(
            &B64.decode(claim["publicKeyEd25519"].as_str().unwrap())
                .unwrap()
                .try_into()
                .unwrap(),
        )
        .unwrap();
        let signature = Signature::from_slice(
            &B64.decode(description["signature"].as_str().unwrap())
                .unwrap(),
        )
        .unwrap();
        server
            .verify_strict(canonical.as_bytes(), &signature)
            .unwrap();
        assert_eq!(description["code"].as_str().unwrap().len(), 8);
        assert!(
            Service::listen_at(dir.path().into(), None, addr, true, Webhooks::PublicOnly)
                .await
                .is_err()
        );
        let (_, pending) = Bootstrap::prepare(dir.path().into(), None, addr).unwrap();
        assert!(pending.is_none());
        let service =
            Service::listen_at(dir.path().into(), None, addr, false, Webhooks::PublicOnly)
                .await
                .unwrap();
        let db = rusqlite::Connection::open(dir.path().join("meatbox.sqlite3")).unwrap();
        if expired {
            db.execute(
                "UPDATE pending_bootstrap SET created_at=0,claim_expires_at=300",
                [],
            )
            .unwrap();
        }
        let id = format!("cred_{}", B64.encode([7; 16]));
        let token = format!("mbx_owner_device_{id}.{}", B64.encode([1; 32]));
        let hash = hex::encode(Sha256::digest(&token));
        let attempt = |signer: &SigningKey| {
            let signed = signer.sign(format!("{canonical}\n{id}\n{hash}").as_bytes());
            post(
                service.router(),
                "/v1/bootstrap/claim",
                None,
                json!({"claim":claim,
                "credentialId":id,"tokenHash":hash,"signature":B64.encode(signed.to_bytes())}),
            )
        };
        assert_eq!(attempt(&SigningKey::from_bytes(&[3; 32])).await.0, 403);
        assert_eq!(attempt(&key).await.0, if expired { 403 } else { 200 });
        assert_eq!(attempt(&key).await.0, 403);
        let session = send(
            service.router(),
            request("GET", "/v1/session", Some(&token)),
            Value::Null,
        )
        .await;
        assert_eq!(session.0, if expired { 401 } else { 200 });
        if !expired {
            assert_eq!(session.2["credentialId"], id);
        }
        let count: i64 = db
            .query_row("SELECT count(*) FROM projects", [], |r| r.get(0))
            .unwrap();
        assert_eq!(count, i64::from(!expired));
        let resume = |key: &str| {
            meatbox_server::bootstrap::resume_remote(
                dir.path().into(),
                endpoint,
                endpoint,
                "install-test",
                key,
                claim["accountId"].as_str().unwrap(),
                claim["publicKeyEd25519"].as_str().unwrap(),
            )
        };
        assert!(resume(&B64.encode([9; 32])).is_err());
        let result = resume(claim["claimPublicKey"].as_str().unwrap());
        if expired {
            let renewed = result.unwrap();
            assert_ne!(renewed["claim"]["proposalId"], claim["proposalId"]);
            assert_eq!(attempt(&key).await.0, 403);
            assert_eq!(
                resume(claim["claimPublicKey"].as_str().unwrap()).unwrap(),
                renewed
            );
        } else {
            assert!(result.is_err());
        }
    }
}

#[tokio::test]
async fn an_unclaimed_remote_account_follows_a_retried_serve_url() {
    use ed25519_dalek::{Signer, SigningKey};
    use sha2::{Digest, Sha256};
    let dir = tempfile::tempdir().unwrap();
    let key = SigningKey::from_bytes(&[8; 32]);
    let claim_key = B64.encode(key.verifying_key().to_bytes());
    let (first, second) = ("https://inbox.example:7443", "https://inbox.example:8443");
    let original = meatbox_server::bootstrap::remote(
        dir.path().into(),
        first.into(),
        "install-test".into(),
        claim_key.clone(),
    )
    .unwrap();
    let account = original["claim"]["accountId"].as_str().unwrap();
    let public_key = original["claim"]["publicKeyEd25519"].as_str().unwrap();
    let addr = "127.0.0.1:7420".parse().unwrap();
    let service = Service::listen_at(dir.path().into(), None, addr, false, Webhooks::PublicOnly)
        .await
        .unwrap();
    let resume = |from: &str, to: &str, install: &str, claim_key: &str| {
        meatbox_server::bootstrap::resume_remote(
            dir.path().into(),
            from,
            to,
            install,
            claim_key,
            account,
            public_key,
        )
    };
    assert!(resume(first, second, "install-other", &claim_key).is_err());
    assert!(resume(first, second, "install-test", &B64.encode([9; 32])).is_err());
    let moved = resume(first, second, "install-test", &claim_key).unwrap();
    let claim = &moved["claim"];
    assert_eq!(claim["publicUrl"], second);
    assert_ne!(claim["proposalId"], original["claim"]["proposalId"]);
    let canonical = format!(
        "meatbox-bootstrap-v1\n{account}\n{public_key}\n{second}\ninstall-test\n{}\n{claim_key}\n{}",
        claim["proposalId"].as_str().unwrap(),
        claim["expiresAt"]
    );
    VerifyingKey::from_bytes(&B64.decode(public_key).unwrap().try_into().unwrap())
        .unwrap()
        .verify_strict(
            canonical.as_bytes(),
            &Signature::from_slice(&B64.decode(moved["signature"].as_str().unwrap()).unwrap())
                .unwrap(),
        )
        .unwrap();
    let challenge = json!({"challenge":B64.encode([0; 32])});
    let identity = post(service.router(), "/v1/identity", None, challenge).await;
    assert_eq!(identity.1["publicUrl"], second);
    let id = format!("cred_{}", B64.encode([7; 16]));
    let hash = hex::encode(Sha256::digest(format!("mbx_owner_device_{id}.token")));
    let attempt = |claim: &Value, canonical: &str| {
        let signed = key.sign(format!("{canonical}\n{id}\n{hash}").as_bytes());
        post(
            service.router(),
            "/v1/bootstrap/claim",
            None,
            json!({"claim":claim,"credentialId":id,"tokenHash":hash,
                "signature":B64.encode(signed.to_bytes())}),
        )
    };
    let stale = canonical.replace(second, first).replace(
        claim["proposalId"].as_str().unwrap(),
        original["claim"]["proposalId"].as_str().unwrap(),
    );
    assert_eq!(attempt(&original["claim"], &stale).await.0, 403);
    assert_eq!(attempt(claim, &canonical).await.0, 200);
    assert!(resume(
        second,
        "https://inbox.example:9443",
        "install-test",
        &claim_key
    )
    .is_err());
}

#[tokio::test]
async fn migration_from_seven_retains_local_bootstrap() {
    let dir = tempfile::tempdir().unwrap();
    let addr = "127.0.0.1:7420".parse().unwrap();
    let (first, pending) = Bootstrap::prepare(dir.path().into(), None, addr).unwrap();
    drop(pending);
    let db = rusqlite::Connection::open(dir.path().join("meatbox.sqlite3")).unwrap();
    db.execute_batch(
        "ALTER TABLE t3_binding_challenges ADD COLUMN t3_project_id TEXT;
        ALTER TABLE accounts DROP COLUMN show_real_after_previews;
        ALTER TABLE conversation_routes DROP COLUMN accepts_questions;
        ALTER TABLE push_registrations DROP COLUMN last_apns_reason;
        DROP TABLE push_clears;
        DROP TABLE live_sync_connections;
        ALTER TABLE push_deliveries DROP COLUMN not_before_ms;
        ALTER TABLE notification_intents DROP COLUMN event_seq;
        ALTER TABLE push_registrations DROP COLUMN sounds_enabled;
        DROP TABLE publisher_grants;
        ALTER TABLE credentials DROP COLUMN workflow_environment_id;
        ALTER TABLE pair_requests DROP COLUMN approved_project_ids_json;
        ALTER TABLE pair_requests DROP COLUMN environment_id;
        ALTER TABLE pair_requests DROP COLUMN purpose;
        ALTER TABLE pending_bootstrap DROP COLUMN claim_expires_at;
        ALTER TABLE pending_bootstrap DROP COLUMN claim_public_key;
        DELETE FROM schema_migrations WHERE version>=8;",
    )
    .unwrap();
    let (next, pending) = Bootstrap::prepare(dir.path().into(), None, addr).unwrap();
    assert_eq!(first["accountId"], next["accountId"]);
    assert_eq!(
        db.query_row("SELECT max(version) FROM schema_migrations", [], |r| r
            .get::<_, i64>(0))
            .unwrap(),
        16
    );
    assert!(db
        .execute(
            "UPDATE pending_bootstrap SET claim_public_key=zeroblob(32)",
            []
        )
        .is_err());
    pending
        .unwrap()
        .commit(next["proposalId"].as_str().unwrap(), |_| Ok(()))
        .unwrap();
    assert!(db
        .execute(
            "UPDATE credentials SET workflow_environment_id='env' WHERE kind='owner_device'",
            []
        )
        .is_err());
}
