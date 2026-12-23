use super::*;
use subtle::ConstantTimeEq;

const UNAUTHORIZED: Error = Error::new(StatusCode::UNAUTHORIZED, "unauthorized");

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Grants {
    pub credential_kind: String,
    pub label: String,
    #[serde(default)]
    pub allowed_operations: Vec<String>,
    #[serde(default)]
    pub allow_all_projects: bool,
    #[serde(default)]
    pub allowed_project_ids: Vec<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Credential {
    pub credential_id: String,
    #[serde(flatten)]
    pub grants: Grants,
}

impl Credential {
    pub fn workflow(&self, conn: &Connection) -> Result<Option<String>> {
        Ok(conn.query_row(
            "SELECT workflow_environment_id FROM credentials WHERE credential_id=?",
            [&self.credential_id],
            |r| r.get(0),
        )?)
    }
    pub fn require_owner(&self) -> Result<()> {
        if self.grants.manages() {
            Ok(())
        } else {
            Err(FORBIDDEN)
        }
    }
}

impl Grants {
    pub fn manages(&self) -> bool {
        self.credential_kind == "owner_device"
            && self.allow_all_projects
            && self
                .allowed_operations
                .iter()
                .any(|op| op == "*" || op == "manage")
    }

    pub fn owner() -> Self {
        Self {
            credential_kind: "owner_device".into(),
            label: "Bootstrap owner".into(),
            allowed_operations: vec!["*".into()],
            allow_all_projects: true,
            allowed_project_ids: vec![],
        }
    }

    pub fn validate(&self, conn: &Connection, account: &Account) -> Result<()> {
        if !matches!(self.credential_kind.as_str(), "owner_device" | "publisher")
            || self.label.trim().is_empty()
            || self.allow_all_projects && !self.allowed_project_ids.is_empty()
        {
            return Err(INVALID);
        }
        for (i, project) in self.allowed_project_ids.iter().enumerate() {
            if self.allowed_project_ids[..i].contains(project) {
                return Err(INVALID);
            }
            projects::exists(conn, account, project)?;
        }
        Ok(())
    }

    pub fn issue(self, conn: &Connection, account: &Account) -> Result<(Credential, String)> {
        let (credential_id, token) = self.propose()?;
        Ok((self.insert(conn, account, credential_id, &token)?, token))
    }

    pub fn propose(&self) -> Result<(String, String)> {
        let credential_id = id("cred")?;
        let token = format!(
            "mbx_{}_{}.{}",
            self.credential_kind,
            credential_id,
            B64.encode(random::<32>()?)
        );
        Ok((credential_id, token))
    }

    pub fn insert(
        self,
        conn: &Connection,
        account: &Account,
        credential_id: String,
        token: &str,
    ) -> Result<Credential> {
        self.insert_hash(conn, account, credential_id, Sha256::digest(token).into())
    }

    pub fn insert_hash(
        self,
        conn: &Connection,
        account: &Account,
        credential_id: String,
        hash: [u8; 32],
    ) -> Result<Credential> {
        self.validate(conn, account)?;
        conn.execute(
            "INSERT INTO credentials(credential_id,account_id,kind,label,secret_hash,
                allowed_operations_json,allow_all_projects) VALUES (?,?,?,?,?,?,?)",
            params![
                credential_id,
                account.account_id,
                self.credential_kind,
                self.label,
                &hash[..],
                serde_json::to_string(&self.allowed_operations)?,
                self.allow_all_projects
            ],
        )?;
        for project in &self.allowed_project_ids {
            conn.execute(
                "INSERT INTO credential_project_grants VALUES (?,?,?)",
                params![account.account_id, credential_id, project],
            )?;
        }
        Ok(Credential {
            credential_id,
            grants: self,
        })
    }
}

pub(super) fn authenticate(
    conn: &Connection,
    account: &Account,
    headers: &HeaderMap,
) -> Result<Credential> {
    let caller = verify(conn, account, headers)?;
    if t3_installations::identity(conn, &caller)?.is_some() {
        return Err(FORBIDDEN);
    }
    Ok(caller)
}

pub(super) fn load_active(
    conn: &Connection,
    account: &Account,
    credential_id: &str,
) -> Result<Option<Credential>> {
    let (kind, label, ops, all): (String, String, String, bool) = match conn
        .query_row(
            "SELECT kind,label,allowed_operations_json,allow_all_projects
             FROM credentials WHERE account_id=? AND credential_id=? AND revoked_at IS NULL
             AND (expires_at IS NULL OR expires_at>?)",
            params![account.account_id, credential_id, now()],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .optional()?
    {
        Some(row) => row,
        None => return Ok(None),
    };
    let allowed_project_ids = conn
        .prepare(
            "SELECT project_id FROM credential_project_grants WHERE account_id=? AND credential_id=?
             ORDER BY project_id",
        )?
        .query_map(params![account.account_id, credential_id], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    Ok(Some(Credential {
        credential_id: credential_id.to_owned(),
        grants: Grants {
            credential_kind: kind,
            label,
            allowed_operations: serde_json::from_str(&ops)?,
            allow_all_projects: all,
            allowed_project_ids,
        },
    }))
}

pub(super) fn verify(
    conn: &Connection,
    account: &Account,
    headers: &HeaderMap,
) -> Result<Credential> {
    let token = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|value| {
            let mut parts = value.split_ascii_whitespace();
            let scheme = parts.next()?;
            let token = parts.next()?;
            (scheme.eq_ignore_ascii_case("bearer") && parts.next().is_none()).then_some(token)
        })
        .ok_or(UNAUTHORIZED)?;
    let (prefix, secret) = token.split_once('.').ok_or(UNAUTHORIZED)?;
    let (_, suffix) = prefix.split_once("_cred_").ok_or(UNAUTHORIZED)?;
    let credential_id = format!("cred_{suffix}");
    let hash: Vec<u8> = conn
        .query_row(
            "SELECT secret_hash
         FROM credentials WHERE account_id=? AND credential_id=? AND revoked_at IS NULL
         AND (expires_at IS NULL OR expires_at>?)",
            params![account.account_id, credential_id, now()],
            |r| r.get(0),
        )
        .optional()?
        .ok_or(UNAUTHORIZED)?;
    let caller = load_active(conn, account, &credential_id)?.ok_or(UNAUTHORIZED)?;
    if secret.len() != 43
        || prefix != format!("mbx_{}_{}", caller.grants.credential_kind, credential_id)
        || !bool::from(hash.ct_eq(&Sha256::digest(token)[..]))
    {
        return Err(UNAUTHORIZED);
    }
    Ok(caller)
}

pub(super) async fn session(auth: Auth) -> Result<Response> {
    auth.run(|conn, account, credential| {
        let mut data = json!(account);
        if let (Value::Object(fields), Value::Object(identity)) = (&mut data, json!(credential)) {
            fields.extend(identity);
        }
        let workflow = credential.workflow(conn)?;
        data["workflowEnvironmentId"] = json!(workflow);
        data["configVersion"] = json!(account.version(conn)?);
        data["serverTime"] = json!(timestamp(now())?);
        Ok(Json(data).into_response())
    })
    .await
}

pub(super) async fn create(auth: Auth, Json(grants): Json<Grants>) -> Result<Response> {
    auth.run(move |conn, account, owner| {
        owner.require_owner()?;
        let (credential, token) = grants.issue(conn, account)?;
        Ok((
            StatusCode::CREATED,
            Json(json!({
                "credentialId":credential.credential_id,"token":token,
                "publicUrl":account.public_url,"publicKeyEd25519":account.public_key_ed25519,
            })),
        )
            .into_response())
    })
    .await
}

pub(super) async fn list(auth: Auth) -> Result<Response> {
    auth.run(|conn, account, owner| {
        owner.require_owner()?;
        let mut stmt = conn.prepare(
            "SELECT credential_id,kind,label,allow_all_projects,allowed_operations_json,revoked_at,
             (SELECT json_group_array(project_id) FROM credential_project_grants g
              WHERE g.credential_id=c.credential_id)
             FROM credentials c WHERE account_id=? ORDER BY rowid",
        )?;
        let mut rows = stmt.query([&account.account_id])?;
        let mut items = Vec::new();
        while let Some(r) = rows.next()? {
            items.push(json!({
                "credentialId":r.get::<_,String>(0)?, "credentialKind":r.get::<_,String>(1)?,
                "label":r.get::<_,String>(2)?, "allowAllProjects":r.get::<_,bool>(3)?,
                "allowedOperations":serde_json::from_str::<Vec<String>>(&r.get::<_,String>(4)?)?,
                "revokedAt":r.get::<_,Option<String>>(5)?,
                "allowedProjectIds":serde_json::from_str::<Vec<String>>(&r.get::<_,String>(6)?)?,
            }));
        }
        Ok(Json(json!({"credentials":items})).into_response())
    })
    .await
}

pub(super) async fn revoke(auth: Auth, Path(id): Path<String>) -> Result<Response> {
    auth.run(move |conn, account, owner| {
        owner.require_owner()?;
        let revoked_at: String = conn
            .query_row(
                "UPDATE credentials SET revoked_at=coalesce(revoked_at,?)
             WHERE account_id=? AND credential_id=? RETURNING revoked_at",
                params![timestamp(now())?, account.account_id, id],
                |r| r.get(0),
            )
            .optional()?
            .ok_or(MISSING)?;
        conn.execute(
            "DELETE FROM push_registrations WHERE account_id=? AND credential_id=?",
            params![account.account_id, id],
        )?;
        let owners: i64 = conn.query_row(
            "SELECT count(*) FROM credentials WHERE account_id=? AND kind='owner_device'
             AND allow_all_projects AND revoked_at IS NULL AND (expires_at IS NULL OR expires_at>?)
             AND EXISTS(SELECT 1 FROM json_each(allowed_operations_json)
                        WHERE value IN ('*','manage'))",
            params![account.account_id, now()],
            |r| r.get(0),
        )?;
        if owners == 0 {
            return Err(Error::new(StatusCode::CONFLICT, "last_owner_credential"));
        }
        Ok(Json(json!({"credentialId":id,"revokedAt":revoked_at})).into_response())
    })
    .await
}
