use super::*;

pub(super) fn routes() -> Router<App> {
    Router::new()
        .route("/v1/t3/installations", post(provision))
        .route("/v1/t3/installations/{id}", axum::routing::put(update))
        .route("/v1/t3/installations/{id}/rotate", post(rotate))
        .route("/v1/t3/installations/{id}/tasks", get(tasks))
}

pub(super) fn identity(conn: &Connection, caller: &Credential) -> Result<Option<(String, String)>> {
    Ok(conn
        .query_row(
            "SELECT installation_id,environment_id FROM t3_installations WHERE credential_id=?",
            [&caller.credential_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Scope {
    environment_id: String,
    projects: std::collections::BTreeMap<String, String>,
}

impl Scope {
    fn reconcile(&self, conn: &Connection, account: &Account, installation: &str) -> Result<Value> {
        let credential: String = conn
            .query_row(
                "UPDATE t3_installations SET updated_at=? WHERE account_id=? AND installation_id=?
             AND environment_id=? AND revoked_at IS NULL RETURNING credential_id",
                params![
                    timestamp(now())?,
                    account.account_id,
                    installation,
                    self.environment_id
                ],
                |r| r.get(0),
            )
            .optional()?
            .ok_or(MISSING)?;
        conn.execute(
            "DELETE FROM credential_project_grants WHERE credential_id=?",
            [&credential],
        )?;
        conn.execute(
            "DELETE FROM t3_installation_projects WHERE installation_id=?",
            [installation],
        )?;
        for (instance, project) in &self.projects {
            if instance.trim().is_empty() {
                return Err(INVALID);
            }
            projects::exists(conn, account, project)?;
            conn.execute(
                "INSERT INTO t3_installation_projects VALUES (?,?,?,?)",
                params![account.account_id, installation, instance, project],
            )?;
            conn.execute(
                "INSERT OR IGNORE INTO credential_project_grants VALUES (?,?,?)",
                params![account.account_id, credential, project],
            )?;
        }
        conn.execute(
            "UPDATE delivery_events SET last_error=NULL,next_retry_at=0 WHERE account_id=?
            AND delivery IN ('saved','transportAccepted') AND last_error='t3_setup_required'",
            [&account.account_id],
        )?;
        Ok(
            json!({"installationId":installation,"credentialId":credential,
            "environmentId":self.environment_id}),
        )
    }
}

async fn provision(auth: Auth, Json(scope): Json<Scope>) -> Result<Response> {
    auth.run(move |conn, account, owner| {
        owner.require_owner()?;
        if scope.environment_id.trim().is_empty() {
            return Err(INVALID);
        }
        let (agent, token) = Grants {
            credential_kind: "publisher".into(),
            label: format!("T3 {}", scope.environment_id),
            allow_all_projects: false,
            allowed_operations: vec!["publish".into(), "route".into()],
            allowed_project_ids: vec![],
        }
        .issue(conn, account)?;
        let installation = id("t3")?;
        let at = timestamp(now())?;
        conn.execute(
            "INSERT INTO t3_installations VALUES (?,?,?,?,?,?,NULL)",
            params![
                account.account_id,
                installation,
                scope.environment_id,
                agent.credential_id,
                at,
                at
            ],
        )?;
        let mut result = scope.reconcile(conn, account, &installation)?;
        result["token"] = json!(token);
        Ok((StatusCode::CREATED, Json(result)).into_response())
    })
    .await
}

async fn update(auth: Auth, Path(id): Path<String>, Json(scope): Json<Scope>) -> Result<Response> {
    auth.run(move |conn, account, owner| {
        owner.require_owner()?;
        Ok(Json(scope.reconcile(conn, account, &id)?).into_response())
    })
    .await
}

async fn rotate(auth: Auth, Path(id): Path<String>) -> Result<Response> {
    auth.run(move |conn, account, owner| {
        owner.require_owner()?;
        let credential: String = conn
            .query_row(
                "UPDATE t3_installations SET updated_at=? WHERE account_id=? AND installation_id=?
             AND revoked_at IS NULL RETURNING credential_id",
                params![timestamp(now())?, account.account_id, id],
                |r| r.get(0),
            )
            .optional()?
            .ok_or(MISSING)?;
        let token = format!("mbx_publisher_{credential}.{}", B64.encode(random::<32>()?));
        conn.execute(
            "UPDATE credentials SET secret_hash=? WHERE credential_id=?",
            params![&Sha256::digest(&token)[..], credential],
        )?;
        Ok(
            Json(json!({"installationId":id,"credentialId":credential,"token":token}))
                .into_response(),
        )
    })
    .await
}

async fn tasks(auth: Auth, Path(id): Path<String>) -> Result<Response> {
    auth.run(move |conn, account, owner| {
        owner.require_owner()?;
        let mut rows = conn.prepare(
            "SELECT task_id,expected_json FROM t3_scheduled_tasks
            JOIN t3_installations USING(installation_id) WHERE account_id=? AND installation_id=?",
        )?;
        let mut tasks = json!({});
        for row in rows.query_map(params![account.account_id, id], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
        })? {
            let (task, raw) = row?;
            tasks[task] = serde_json::from_str(&raw)?;
        }
        Ok(Json(tasks).into_response())
    })
    .await
}
