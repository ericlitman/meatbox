use super::*;

pub(super) enum Mode {
    Serve,
    Owner,
    Local(String),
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
                    "UPDATE pending_bootstrap SET proposal_id=?, created_at=? WHERE account_id=?",
                    params![proposal, now(), account.account_id],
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
                 AND NOT EXISTS (SELECT 1 FROM credentials)",
                    params![account.account_id, confirmation],
                )? != 1
                {
                    return Err(FORBIDDEN);
                }
                Grants::owner().insert(conn, account, self.credential, &self.token)?;
                let project = id("prj")?;
                conn.execute(
                    "INSERT INTO projects(project_id,account_id,slug,display_name)
                VALUES (?,?,'local','Local')",
                    params![project, account.account_id],
                )?;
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
