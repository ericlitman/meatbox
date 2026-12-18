use super::*;
use ed25519_dalek::{Signature, Signer, VerifyingKey};

pub(super) enum Mode {
    Serve,
    Owner,
    Local(String),
    Remote(String, [u8; 32]),
}

impl From<bool> for Mode {
    fn from(issue: bool) -> Self {
        if issue {
            Self::Owner
        } else {
            Self::Serve
        }
    }
}

pub fn conflict(error: &ServiceError) -> bool {
    matches!(
        error.downcast_ref::<std::fs::TryLockError>(),
        Some(std::fs::TryLockError::WouldBlock)
    )
}

pub struct Bootstrap {
    db: App,
    proposal: String,
    credential: String,
    token: String,
}

impl Bootstrap {
    pub fn prepare(
        dir: PathBuf,
        url: Option<String>,
        addr: SocketAddr,
    ) -> std::result::Result<(Value, Option<Self>), ServiceError> {
        let proposal = id("proposal").map_err(|e| e.1)?;
        let db = Database::open(
            dir,
            url,
            endpoint::inferred(addr),
            Mode::Local(proposal.clone()),
            Webhooks::PublicOnly,
            Arc::new(push::NoopPushProvider),
        )?
        .db;
        let mut data = json!(db.account);
        let status = db
            .run(Access::Write, |conn, account| {
                let status = if conn.query_row(
                    "SELECT EXISTS(SELECT 1 FROM credentials)",
                    [],
                    |r| r.get::<_, bool>(0),
                )? {
                    "already_initialized"
                } else if conn.execute(
                    "UPDATE pending_bootstrap SET proposal_id=?, created_at=?,claim_public_key=NULL,claim_expires_at=NULL WHERE account_id=? AND (claim_expires_at IS NULL OR claim_expires_at<=?)",
                    params![proposal, now(), account.account_id,now()],
                )? == 0
                {
                    "existing_unowned"
                } else {
                    "proposal"
                };
                Ok((status, true))
            })
            .map_err(|e| e.1)?;
        data["status"] = json!(status);
        if status != "proposal" {
            return Ok((data, None));
        }
        let (credential, token) = Grants::owner().propose().map_err(|e| e.1)?;
        data["proposalId"] = json!(proposal);
        data["credentialId"] = json!(credential);
        data["ownerToken"] = json!(token);
        Ok((
            data,
            Some(Self {
                db,
                proposal,
                credential,
                token,
            }),
        ))
    }

    pub fn commit<T>(
        self,
        confirmation: &str,
        stage: impl FnOnce(Value) -> std::io::Result<T>,
    ) -> std::result::Result<(Value, T), ServiceError> {
        if self.proposal != confirmation {
            return Err("bootstrap confirmation mismatch".into());
        }
        self.db
            .run(Access::Write, |conn, account| {
                if conn.execute(
                    "DELETE FROM pending_bootstrap WHERE account_id=? AND proposal_id=?
                 AND claim_public_key IS NULL AND NOT EXISTS (SELECT 1 FROM credentials)",
                    params![account.account_id, confirmation],
                )? != 1
                {
                    return Err(FORBIDDEN);
                }
                Grants::owner().insert(conn, account, self.credential, &self.token)?;
                let project = initial_project(conn, account)?;
                let (publisher, token) = Grants {
                    credential_kind: "publisher".into(),
                    label: "Local CLI".into(),
                    allowed_operations: vec!["publish".into()],
                    allow_all_projects: false,
                    allowed_project_ids: vec![project.clone()],
                }
                .issue(conn, account)?;
                let mut profile = json!(account);
                profile["config"] = projects::configuration(conn, account, &publisher.grants)?;
                profile["credentialId"] = json!(publisher.credential_id);
                profile["credentialKind"] = json!(publisher.grants.credential_kind);
                profile["manages"] = json!(false);
                profile["token"] = json!(token);
                let staged = stage(profile)?;
                let receipt = json!({"status":"committed", "accountId":account.account_id,
                "projectId":project, "publisherCredentialId":publisher.credential_id});
                Ok(((receipt, staged), true))
            })
            .map_err(|e| e.1.into())
    }
}

fn initial_project(conn: &Connection, account: &Account) -> Result<String> {
    let project = id("prj")?;
    conn.execute(
        "INSERT INTO projects(project_id,account_id,slug,display_name)
        VALUES (?,?,'local','Local')",
        params![project, account.account_id],
    )?;
    Ok(project)
}

#[derive(Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct Claim {
    account_id: String,
    public_key_ed25519: String,
    public_url: String,
    installation_id: String,
    proposal_id: String,
    claim_public_key: String,
    expires_at: i64,
}

impl Claim {
    fn load(conn: &Connection, account: &Account) -> Result<Self> {
        conn.query_row(
            "SELECT managed_install_id,proposal_id,claim_public_key,claim_expires_at
         FROM pending_bootstrap WHERE account_id=? AND claim_expires_at>?
         AND NOT EXISTS(SELECT 1 FROM credentials)",
            params![account.account_id, now()],
            |r| {
                Ok(Self {
                    account_id: account.account_id.clone(),
                    public_key_ed25519: account.public_key_ed25519.clone(),
                    public_url: account.public_url.clone(),
                    installation_id: r.get(0)?,
                    proposal_id: r.get(1)?,
                    claim_public_key: B64.encode(r.get::<_, Vec<u8>>(2)?),
                    expires_at: r.get(3)?,
                })
            },
        )
        .optional()?
        .ok_or(FORBIDDEN)
    }
    fn canonical(&self) -> String {
        format!(
            "meatbox-bootstrap-v1\n{}\n{}\n{}\n{}\n{}\n{}\n{}",
            self.account_id,
            self.public_key_ed25519,
            self.public_url,
            self.installation_id,
            self.proposal_id,
            self.claim_public_key,
            self.expires_at
        )
    }
}

pub fn remote(
    dir: PathBuf,
    url: String,
    install: String,
    key: String,
) -> std::result::Result<Value, ServiceError> {
    let bytes: [u8; 32] = B64
        .decode(&key)?
        .try_into()
        .map_err(|_| "invalid claim key")?;
    if VerifyingKey::from_bytes(&bytes)?.is_weak()
        || !url.starts_with("https://")
        || install.is_empty()
        || !install
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
    {
        return Err("invalid remote installation".into());
    }
    let service = Database::open(
        dir,
        Some(url),
        String::new(),
        Mode::Remote(install.clone(), bytes),
        Webhooks::PublicOnly,
        Arc::new(push::NoopPushProvider),
    )?;
    service
        .db
        .run(Access::Write, |conn, account| {
            Ok((description(conn, account, &install, &key)?, true))
        })
        .map_err(|e| e.1.into())
}

pub fn resume_remote(
    dir: PathBuf,
    from: &str,
    url: &str,
    install: &str,
    key: &str,
    account_id: &str,
    public_key: &str,
) -> std::result::Result<Value, ServiceError> {
    let mut db = Connection::open_with_flags(
        dir.join("meatbox.sqlite3"),
        rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE,
    )?;
    let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    let mut account = Account::read(&tx, dir.join("blobs"), Webhooks::PublicOnly)?;
    if account.public_url != from
        || account.account_id != account_id
        || account.public_key_ed25519 != public_key
    {
        return Err("remote account changed".into());
    }
    if from != url {
        if !url.starts_with("https://") || !endpoint::valid_target(url) {
            return Err("invalid remote installation".into());
        }
        let start = now();
        if tx.execute(
            "UPDATE pending_bootstrap SET proposal_id=?,created_at=?,claim_expires_at=?
             WHERE account_id=? AND managed_install_id=? AND claim_public_key=?
             AND NOT EXISTS(SELECT 1 FROM credentials)",
            params![
                id("proposal").map_err(|e| e.1)?,
                start,
                start + 300,
                account.account_id,
                install,
                B64.decode(key)?
            ],
        )? != 1
        {
            return Err("remote account already claimed".into());
        }
        tx.execute(
            "UPDATE accounts SET public_url=?,config_version=config_version+1 WHERE account_id=?",
            params![url, account.account_id],
        )?;
        account.public_url = url.to_owned();
    }
    let result = description(&tx, &account, install, key).map_err(|e| e.1)?;
    tx.commit()?;
    Ok(result)
}

fn description(conn: &Connection, account: &Account, install: &str, key: &str) -> Result<Value> {
    let start = now();
    let bytes = B64.decode(key).map_err(|_| INVALID)?;
    conn.execute(
        "UPDATE pending_bootstrap SET proposal_id=?,created_at=?,claim_expires_at=?
         WHERE managed_install_id=? AND claim_public_key=? AND claim_expires_at<=?
         AND account_id=? AND NOT EXISTS(SELECT 1 FROM credentials)",
        params![
            id("proposal")?,
            start,
            start + 300,
            install,
            bytes,
            start,
            account.account_id
        ],
    )?;
    let claim = Claim::load(conn, account)?;
    if claim.installation_id != install || claim.claim_public_key != key {
        return Err(FORBIDDEN);
    }
    let message = claim.canonical();
    Ok(json!({
        "claim": claim,
        "signature": B64.encode(account.key.sign(message.as_bytes()).to_bytes()),
        "code": pair_requests::comparison(&message)
    }))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct Proof {
    claim: Claim,
    credential_id: String,
    token_hash: String,
    signature: String,
}

pub(super) async fn claim(State(db): State<App>, Json(proof): Json<Proof>) -> Result<Json<Value>> {
    db.transaction(Access::Write, move |conn, account| {
        let expected = Claim::load(conn, account)?;
        if expected != proof.claim || !pair_requests::valid_id(&proof.credential_id) {
            return Err(FORBIDDEN);
        }
        let bytes = B64.decode(&expected.claim_public_key).map_err(|_| INVALID)?;
        let key = VerifyingKey::from_bytes(&bytes.try_into().map_err(|_| INVALID)?)
            .map_err(|_| INVALID)?;
        let signature = B64.decode(proof.signature).map_err(|_| INVALID)?;
        let signature = Signature::from_slice(&signature).map_err(|_| INVALID)?;
        let message = format!("{}\n{}\n{}", expected.canonical(), proof.credential_id, proof.token_hash);
        key.verify_strict(message.as_bytes(), &signature).map_err(|_| FORBIDDEN)?;
        if conn.execute(
            "DELETE FROM pending_bootstrap WHERE account_id=? AND proposal_id=? AND claim_expires_at>?",
            params![account.account_id, expected.proposal_id, now()],
        )? != 1 {
            return Err(FORBIDDEN);
        }
        Grants::owner().insert_hash(
            conn, account, proof.credential_id, pair_requests::hash(&proof.token_hash)?,
        )?;
        let project = initial_project(conn, account)?;
        Ok((Json(json!({"projectId":project})), true))
    }).await
}
